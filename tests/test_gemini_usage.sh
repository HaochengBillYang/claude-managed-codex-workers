#!/bin/bash
# Tests gemini-usage.sh with stub agy binaries.
# Never runs the real agy. bash 3.2 compatible; works with BSD and GNU tools.
set -u
set -o pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
USAGE=$REPO/skills/codex/scripts/gemini-usage.sh
TEMP=$(mktemp -d /tmp/gemini-usage-test.XXXXXX) || exit 1
trap 'rm -rf -- "$TEMP"' EXIT

export HOME="$TEMP/home" TZ=UTC0 LC_ALL=C
unset CODEX_SQUEEZE_MAX GEMINI_USAGE_FILE
mkdir -p "$HOME" "$TEMP/bin" || exit 1

USAGE_TEST_NOW=$(/bin/date +%s) || exit 1
export USAGE_TEST_NOW
cat > "$TEMP/bin/date" <<'STUB'
#!/bin/bash
if [[ $# -eq 1 && $1 == +%s ]]; then
  printf '%s\n' "$USAGE_TEST_NOW"
else
  /bin/date "$@"
fi
STUB
cat > "$TEMP/bin/sleep" <<'STUB'
#!/bin/bash
if [[ -n ${AGY_TEST_JOINED:-} ]]; then : > "$AGY_TEST_JOINED"; fi
exec /bin/sleep "$@"
STUB
chmod +x "$TEMP/bin/date" "$TEMP/bin/sleep" || exit 1
export PATH="$TEMP/bin:$PATH"

to_iso() {
  /bin/date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || /bin/date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

PRIMARY_RESET=$((USAGE_TEST_NOW + 2 * 3600))
# 7 * 18h = 126h remaining out of 168h => 25% of week elapsed
WEEKLY_RESET=$((USAGE_TEST_NOW + 18 * 3600 * 7))
PAST_RESET=$((USAGE_TEST_NOW - 60))

PRIMARY_ISO=$(to_iso "$PRIMARY_RESET") || exit 1
WEEKLY_ISO=$(to_iso "$WEEKLY_RESET") || exit 1
PAST_ISO=$(to_iso "$PAST_RESET") || exit 1

STUB_AGY="$TEMP/bin/agy-stub"
write_agy_json() {
  local rem5h=$1 remwk=$2 iso5h=${3:-$PRIMARY_ISO} isowk=${4:-$WEEKLY_ISO}
  cat > "$STUB_AGY" <<EOF
#!/bin/bash
cat <<'JSON'
{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":$remwk,"reset_time":"$isowk"},{"id":"gemini-5h","window":"5h","remaining_fraction":$rem5h,"reset_time":"$iso5h"}]}]}}}
JSON
EOF
  chmod +x "$STUB_AGY"
}

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }

check() {
  local description=$1 expected=$2 rem5h=$3 remwk=$4
  local iso5h=${5:-$PRIMARY_ISO} isowk=${6:-$WEEKLY_ISO} output
  write_agy_json "$rem5h" "$remwk" "$iso5h" "$isowk" || exit 1
  if output=$(AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1) && [[ ${output##*$'\n'} == "$expected" ]]; then
    ok "$description"
  else
    bad "$description"
    printf 'Expected final line:\n%s\nActual output:\n%s\n' "$expected" "$output"
  fi
}

echo '== Gemini usage status'
# used = round(100 * (1 - remaining_fraction))
# 0.31 -> 69%, 0.60 -> 40% (25% elapsed => ahead=15, not >15)
check 'OK below the throttle thresholds' 'STATUS=OK' 0.31 0.60
# 0.30 -> 70%, 0.75 -> 25% (ahead=0)
check 'THROTTLE at 70% even when weekly usage is on pace' \
  'STATUS=THROTTLE REASON=5h=70%,weekly_ahead_of_pace_by=0pts' 0.30 0.75
# 0.31 -> 69%, 0.59 -> 41% (ahead=16 > 15)
check 'THROTTLE when weekly usage is ahead of pace by >15 pts' \
  'STATUS=THROTTLE REASON=5h=69%,weekly_ahead_of_pace_by=16pts' 0.31 0.59
# 0.10 -> 90%, 0.06 -> 94%
check 'SQUEEZE at 90% with weekly usage below 95%' \
  "STATUS=SQUEEZE UNTIL=$PRIMARY_RESET REASON=5h=90%" 0.10 0.06
# 0.04 -> 96%, 0.06 -> 94%
check 'SQUEEZE at 96% with weekly usage below 95%' \
  "STATUS=SQUEEZE UNTIL=$PRIMARY_RESET REASON=5h=96%" 0.04 0.06
# 0.03 -> 97%, 0.60 -> 40%
check 'BLOCKED at 97% on the 5-hour window' \
  "STATUS=BLOCKED UNTIL=$PRIMARY_RESET REASON=5h_limit" 0.03 0.60
# 0.07 -> 93%, 0.05 -> 95%
check 'BLOCKED at 95% weekly even when 5-hour usage is 93%' \
  "STATUS=BLOCKED UNTIL=$WEEKLY_RESET REASON=weekly_limit" 0.07 0.05
# Past 5h reset makes 100% usage count as zero
check 'A past 5-hour reset makes 100% usage count as zero' \
  'STATUS=OK' 0.00 0.75 "$PAST_ISO"

echo '== Gemini usage failure modes'
cat > "$STUB_AGY" <<'EOF'
#!/bin/bash
echo "Error: Please sign in first." >&2
exit 1
EOF
chmod +x "$STUB_AGY"
output=$(AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=not_signed_in" ]]; then
  ok 'not-signed-in produces STATUS=UNKNOWN REASON=not_signed_in'
else
  bad "not-signed-in (got: ${output##*$'\n'})"
fi

cat > "$STUB_AGY" <<'EOF'
#!/bin/bash
echo "{not valid json"
EOF
chmod +x "$STUB_AGY"
output=$(AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=unreadable_usage" ]]; then
  ok 'malformed JSON produces STATUS=UNKNOWN REASON=unreadable_usage'
else
  bad "malformed JSON (got: ${output##*$'\n'})"
fi

cat > "$STUB_AGY" <<'EOF'
#!/bin/bash
echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}'
EOF
chmod +x "$STUB_AGY"
output=$(AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=unreadable_usage" ]]; then
  ok 'missing buckets produces STATUS=UNKNOWN REASON=unreadable_usage'
else
  bad "missing buckets (got: ${output##*$'\n'})"
fi

echo '== Gemini usage never turns into a model call'
# A stub that logs each call ("MSYS_NO_PATHCONV|args") and answers like agy: `usage --json` per
# $USAGE_MODE, `--print /usage` with the slash-command reply, anything else like a prompt.
CALLS=$TEMP/agy-calls
cat > "$STUB_AGY" <<EOF
#!/bin/bash
printf '%s|%s\n' "\${MSYS_NO_PATHCONV:-}" "\$*" >> "$CALLS"
reply='{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.6,"reset_time":"$WEEKLY_ISO"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"$PRIMARY_ISO"}]}]}}}'
if [ "\$1" = usage ]; then
  case \$USAGE_MODE in
    signin) echo "Please sign in" ;;
    jsonlogin) echo '{"status":"SUCCESS","message":"sign in","command":{"data":{}}}' ;;
    jsonerror) echo '{"status":"ERROR","message":"sign in"}'; exit 1 ;;
    slow) sleep 3; echo help ;;
    nogroups) echo '{"status":"SUCCESS","command":{"name":"usage","data":{}}}' ;;
    unknown)  echo "unknown command: usage" >&2; exit 2 ;;
    help)     echo "Usage: agy [options] [prompt]" ;;
  esac
elif [ "\$1" = --print ] && [ "\$2" = /usage ]; then
  [ "\$USAGE_MODE" != slow ] || sleep 3
  echo "\$reply"
else echo '{"status":"SUCCESS","response":"answered as a prompt"}'
fi
EOF
chmod +x "$STUB_AGY"
calls() { cat "$CALLS" 2>/dev/null | tr '\n' ';'; }

: > "$CALLS"
output=$(USAGE_MODE=nogroups AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=unreadable_usage" && $(calls) == '|usage --json;' ]]; then
  ok 'a usage reply without buckets is unreadable, with no --print fallback'
else
  bad "usage reply without buckets (got: ${output##*$'\n'}; calls: $(calls))"
fi

for mode in signin jsonlogin slow; do
  : > "$CALLS"
  expected='|usage --json;'
  case $mode in
    signin) reason=not_signed_in ;;
    jsonlogin) reason=unreadable_usage ;;
    slow) reason=timeout; expected='|usage --json;1|--print /usage --output-format json;' ;;
  esac
  output=$(GEMINI_USAGE_TIMEOUT=5 USAGE_MODE=$mode AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
  if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=$reason" && $(calls) == "$expected" ]]; then
    ok "$mode reports $reason with expected calls"
  else bad "$mode (got: $output; calls: $(calls))"; fi
done

for mode in unknown help jsonerror; do
  : > "$CALLS"
  output=$(USAGE_MODE=$mode AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
  if [[ ${output##*$'\n'} == STATUS=OK* && $(calls) == '|usage --json;1|--print /usage --output-format json;' ]]; then
    ok "an agy without the usage subcommand ($mode) falls back to /usage with path conversion off"
  else
    bad "fallback for $mode (got: ${output##*$'\n'}; calls: $(calls))"
  fi
done

# No jq anywhere: report it and never call agy (its answer could not be read anyway).
NOJQ_PATH=$TEMP/bin:/usr/bin:/bin
if PATH=$NOJQ_PATH command -v jq >/dev/null 2>&1; then
  echo '  SKIP no-jq case (jq is in /usr/bin or /bin here)'
else
  : > "$CALLS"
  output=$(PATH=$NOJQ_PATH LOCALAPPDATA=$TEMP/no-localappdata USAGE_MODE=unknown AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
  if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=no_jq" && -z $(calls) ]]; then
    ok 'without jq it reports REASON=no_jq and never calls agy'
  else
    bad "no jq (got: ${output##*$'\n'}; calls: $(calls))"
  fi
fi

# Windows: a winget jq.exe that is not on PATH (plugin-launched shells) is still found.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    REAL_JQ=$(command -v jq 2>/dev/null || ls "${LOCALAPPDATA:-}"/Microsoft/WinGet/Packages/jqlang.jq_*/jq.exe 2>/dev/null | head -1)
    if [ -z "$REAL_JQ" ] || PATH=$NOJQ_PATH command -v jq >/dev/null 2>&1; then
      echo '  SKIP winget jq case (no jq to copy, or jq in /usr/bin)'
    else
      mkdir -p "$TEMP/la/Microsoft/WinGet/Packages/jqlang.jq_test" && cp "$REAL_JQ" "$TEMP/la/Microsoft/WinGet/Packages/jqlang.jq_test/jq.exe"
      output=$(PATH=$NOJQ_PATH LOCALAPPDATA=$TEMP/la USAGE_MODE=unknown AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
      if [[ ${output##*$'\n'} == STATUS=OK* ]]; then
        ok 'a winget jq.exe outside PATH is found'
      else
        bad "winget jq outside PATH (got: ${output##*$'\n'})"
      fi
    fi ;;
esac

echo '== A failed sign-in never opens a browser tab'
# The real agy calls `open <login URL>` through PATH, then waits 60 s. A recording `open` stands in for
# the system one, so a regression is recorded here and never reaches a real browser.
printf '#!/bin/bash\necho "$1" >> "%s"\n' "$TEMP/opened" > "$TEMP/bin/open"
chmod +x "$TEMP/bin/open"
cat > "$STUB_AGY" <<'EOF'
#!/bin/bash
trap 'echo "Error: authentication interrupted." >&2; : > "$HOME/login-interrupted"; exit 1' TERM
echo "Authentication required. Please visit the URL to log in:" >&2
open 'https://accounts.google.com/o/oauth2/auth?x=1'
_n=0; while [ $_n -lt 100 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ~10 s
exit 1
EOF
chmod +x "$STUB_AGY"
output=$(AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
if [[ ! -e $TEMP/opened ]]; then ok 'the login URL never reaches the system open'
else bad 'the login URL reached the system open'; fi
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=not_signed_in" ]]; then ok 'a blocked login reports not_signed_in'
else bad "a blocked login (got: ${output##*$'\n'})"; fi
if [[ -f $HOME/login-interrupted ]]; then ok 'a blocked login interrupts agy'; else bad 'a blocked login did not interrupt agy'; fi

CACHE=$HOME/.claude/gemini-usage.json
rm -f "$CACHE" "$CACHE.attempt" "$CACHE.result" "$HOME/login-interrupted"
output=$(AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
wait_for_result() {
  local i
  for ((i=0; i<300; i++)); do
    [[ -f $CACHE.result && ! -d $CACHE.lock ]] && return 0
    sleep 0.1
  done
  return 1
}
if wait_for_result && [[ -f $HOME/login-interrupted && ! -e $TEMP/opened ]]; then
  ok 'the detached refresh also blocks login URLs and interrupts agy'
else bad 'the detached refresh also blocks login URLs and interrupts agy'; fi
output=$(AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
if [[ ${output##*$'\n'} == 'STATUS=UNKNOWN REASON=not_signed_in' ]]; then ok 'the background login failure is reported to later polls'; else bad 'the background login failure is reported to later polls'; fi

echo '== Shared Gemini usage cache'
export AGY_BIN="$STUB_AGY" AGY_TEST_COUNT="$TEMP/count" AGY_TEST_RESPONSE="$TEMP/response"
export AGY_TEST_GATE="$TEMP/release"
cat > "$STUB_AGY" <<'STUB'
#!/bin/bash
printf '%s\n' "$$" >> "$AGY_TEST_COUNT"
for ((attempt=0; attempt<300; attempt++)); do
  [[ -f $AGY_TEST_GATE ]] && break
  sleep 0.1
done
[[ -f $AGY_TEST_GATE ]] || exit 1
if [[ -n ${AGY_TEST_FAILURE:-} ]]; then echo "Please sign in first." >&2; exit 1; fi
cat "$AGY_TEST_RESPONSE"
STUB
chmod +x "$STUB_AGY"
cleanup() {
  local i
  : > "$AGY_TEST_GATE"
  for ((i=0; i<300; i++)); do
    [[ ! -d $CACHE.lock ]] && break
    sleep 0.1
  done
  rm -rf -- "$TEMP"
}
trap cleanup EXIT
write_response() {
  local rem5h=$1 remwk=$2 iso5h=${3:-$PRIMARY_ISO} isowk=${4:-$WEEKLY_ISO}
  printf '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"window":"5h","remaining_fraction":%s,"reset_time":"%s"},{"window":"weekly","remaining_fraction":%s,"reset_time":"%s"}]}]}}}\n' \
    "$rem5h" "$iso5h" "$remwk" "$isowk" > "$AGY_TEST_RESPONSE"
}
cache_fixture() {
  local age=$1 rem5h=$2 remwk=$3 iso5h=${4:-$PRIMARY_ISO}
  printf '{"updated":%s,"buckets":[{"window":"5h","remaining_fraction":%s,"reset_time":"%s"},{"window":"weekly","remaining_fraction":%s,"reset_time":"%s"}]}\n' \
    "$(( USAGE_TEST_NOW - age ))" "$rem5h" "$iso5h" "$remwk" "$WEEKLY_ISO" > "$CACHE"
}
count() { [[ -f $AGY_TEST_COUNT ]] && wc -l < "$AGY_TEST_COUNT" || echo 0; }
wait_for_count() {
  local expected=$1 i
  for ((i=0; i<300; i++)); do
    [[ $(count) -ge $expected ]] && return 0
    sleep 0.1
  done
  return 1
}
expect_status() {
  local description=$1 expected=$2 output
  shift 2
  output=$("$USAGE" "$@" 2>&1)
  if [[ ${output##*$'\n'} == "$expected" ]]; then ok "$description"
  else bad "$description (got: ${output##*$'\n'})"; fi
}
expect_count() {
  if [[ $(count) -eq $2 ]]; then ok "$1"; else bad "$1 (got $(count), want $2)"; fi
}
reset_attempt() { rm -f "$CACHE.attempt" "$CACHE.result"; }
: > "$AGY_TEST_GATE"
reset_attempt
cache_fixture 30 0.98 0.80
write_response 0.02 0.80
output=$("$USAGE")
if [[ ${output##*$'\n'} == 'STATUS=OK' && $output == 'Gemini usage (live)'* ]]; then ok 'a fresh cache is printed as live'; else bad 'a fresh cache is printed as live'; fi
expect_count 'a fresh cache starts no agy' 0
cache_fixture 120 0.00 0.75 "$PAST_ISO"
output=$("$USAGE")
if [[ ${output##*$'\n'} == 'STATUS=OK' && $output == 'Gemini usage (snapshot 2 min old)'* && $output == *'5-hour window: 0% used'* ]]; then
  ok 'a cached reset is applied at print time and the age is shown'
else bad 'a cached reset is applied at print time and the age is shown'; fi
expect_status '--live bypasses a fresh cache' "STATUS=BLOCKED UNTIL=$PRIMARY_RESET REASON=5h_limit" --live
expect_count '--live queries agy even within the retry gap' 1

cache_fixture 360 0.98 0.80
reset_attempt
rm -f "$AGY_TEST_GATE"
output=$("$USAGE")
if [[ ${output##*$'\n'} == 'STATUS=OK' && $output == 'Gemini usage (snapshot 6 min old)'* ]]; then ok 'a stale poll prints the old cache while the worker is gated'; else bad 'a stale poll prints the old cache while the worker is gated'; fi
if wait_for_count 2; then ok 'the stale poll starts a refresh'; else bad 'the stale poll starts a refresh'; fi
pids=()
for i in 1 2 3 4; do
  "$USAGE" > "$TEMP/parallel.$i" 2>&1 &
  pids+=("$!")
done
AGY_TEST_JOINED="$TEMP/live-joined" "$USAGE" --live > "$TEMP/parallel.live" 2>&1 &
live=$!
for pid in "${pids[@]}"; do wait "$pid"; done
all_old=yes
for i in 1 2 3 4; do [[ $(tail -1 "$TEMP/parallel.$i") == 'STATUS=OK' ]] || all_old=no; done
if [[ $all_old == yes ]]; then ok 'parallel polls return old numbers before the gated refresh finishes'; else bad 'parallel polls return old numbers before the gated refresh finishes'; fi
expect_count 'parallel polls start exactly one agy' 2
for ((i=0; i<300; i++)); do
  [[ -f $TEMP/live-joined ]] && break
  sleep 0.1
done
if [[ -f $TEMP/live-joined ]]; then ok 'the live caller waits for the active refresh'; else bad 'the live caller waits for the active refresh'; fi
: > "$AGY_TEST_GATE"
wait "$live"
if [[ $(tail -1 "$TEMP/parallel.live") == "STATUS=BLOCKED UNTIL=$PRIMARY_RESET REASON=5h_limit" ]]; then ok '--live joins the active background query and prints its result'; else bad '--live joins the active background query and prints its result'; fi
expect_count 'the joining live request does not start a second agy' 2
if wait_for_result; then expect_status 'the completed refresh replaces the stale cache' "STATUS=BLOCKED UNTIL=$PRIMARY_RESET REASON=5h_limit"; else bad 'the completed refresh replaces the stale cache'; fi

cache_fixture 360 0.98 0.80
cp "$CACHE" "$TEMP/cache-before-failure"
reset_attempt
AGY_TEST_FAILURE=1 "$USAGE" > "$TEMP/failing-poll"
if [[ $(tail -1 "$TEMP/failing-poll") == 'STATUS=OK' ]] && wait_for_count 3 && wait_for_result && cmp -s "$CACHE" "$TEMP/cache-before-failure"; then
  ok 'failed refresh preserves stale cached numbers'
else bad 'failed refresh preserves stale cached numbers'; fi
for i in 1 2 3; do expect_status "failed refresh keeps usable cache (poll $i)" 'STATUS=OK'; done
expect_count 'failed background attempts are throttled for 120 s' 3
cache_fixture 1801 0.98 0.80
expect_status 'an expired cache gives UNKNOWN with the last failure reason' 'STATUS=UNKNOWN REASON=not_signed_in'
expect_count 'an expired cache also respects the retry gap' 3
AGY_TEST_FAILURE=1 expect_status '--live ignores stale numbers and reports query failure' 'STATUS=UNKNOWN REASON=not_signed_in' --live
expect_count 'failed --live bypasses the retry gap' 4
write_response 0.98 0.80 'not-a-date'
cp "$CACHE" "$TEMP/cache-before-invalid"
expect_status 'an invalid reset time fails live validation' 'STATUS=UNKNOWN REASON=unreadable_usage' --live
if cmp -s "$CACHE" "$TEMP/cache-before-invalid"; then ok 'an invalid answer preserves the successful cache'; else bad 'an invalid answer preserves the successful cache'; fi
expect_count 'invalid live query was attempted' 5

# Empty cache, slow agy: the poll returns within its wait budget, then later reads the result.
rm -f "$CACHE" "$AGY_TEST_GATE"
reset_attempt
write_response 0.98 0.80
expect_status 'cold cache with a gated query reports refreshing' 'STATUS=UNKNOWN REASON=refreshing'
if wait_for_count 6 && [[ -d $CACHE.lock ]]; then ok 'the query survives the cold poll returning'; else bad 'the query survives the cold poll returning'; fi
: > "$AGY_TEST_GATE"
if wait_for_result; then expect_status 'the next poll reads the completed cold refresh' 'STATUS=OK'; else bad 'the next poll reads the completed cold refresh'; fi

# Kill a cold poll while agy is still gated. Closing the caller must not kill the refresh.
rm -f "$CACHE" "$AGY_TEST_GATE"
reset_attempt
"$USAGE" > "$TEMP/killed-poll" 2>&1 &
caller=$!
if wait_for_count 7 && kill -KILL "$caller" 2>/dev/null; then ok 'the cold caller was killed during its refresh'; else bad 'the cold caller was killed during its refresh'; fi
wait "$caller" 2>/dev/null || :
: > "$AGY_TEST_GATE"
if wait_for_result; then expect_status 'the detached refresh completes after its caller is killed' 'STATUS=OK'; else bad 'the detached refresh completes after its caller is killed'; fi
expect_count 'the killed caller leaves exactly one query' 7

# A dead PID must not permanently hold the cache lock.
(exit 0) &
dead=$!
wait "$dead"
mkdir -p "$CACHE.lock/$dead"
cache_fixture 360 0.98 0.80
reset_attempt
expect_status 'a stale cache remains available with a dead lock owner' 'STATUS=OK'
if wait_for_count 8 && wait_for_result && [[ ! -d $CACHE.lock ]]; then ok 'a dead refresh lock is recovered and released'; else bad 'a dead refresh lock is recovered and released'; fi

# Corrupt cache is ignored, with a new successful refresh replacing it.
printf '{bad\n' > "$CACHE"
reset_attempt
output=$("$USAGE")
if [[ ${output##*$'\n'} == 'STATUS=OK' || ${output##*$'\n'} == 'STATUS=UNKNOWN REASON=refreshing' ]] && wait_for_count 9 && wait_for_result; then
  expect_status 'a corrupt cache can be replaced by a successful cold refresh' 'STATUS=OK'
else bad 'a corrupt cache can be replaced by a successful cold refresh'; fi
expect_count 'corrupt cache triggers one query' 9

# Start all callers before any attempt marker exists. This exercises the lock,
# not just the retry gap established by an already-running owner.
cache_fixture 360 0.98 0.80
reset_attempt
rm -f "$AGY_TEST_GATE" "$AGY_TEST_COUNT"
pids=()
for i in 1 2 3 4 5; do
  AGY_TEST_FAILURE=1 "$USAGE" > "$TEMP/start.$i" 2>&1 &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
if wait_for_count 1; then expect_count 'simultaneous stale polls elect exactly one refresh owner' 1; else bad 'simultaneous stale polls elect exactly one refresh owner'; fi
AGY_TEST_JOINED="$TEMP/failure-joined" "$USAGE" --live > "$TEMP/join-failure" 2>&1 &
live=$!
for ((i=0; i<300; i++)); do
  [[ -f $TEMP/failure-joined ]] && break
  sleep 0.1
done
: > "$AGY_TEST_GATE"
wait "$live"
if [[ $(tail -1 "$TEMP/join-failure") == 'STATUS=UNKNOWN REASON=not_signed_in' ]]; then ok 'a live caller joining a failed poll sees that failure'; else bad 'a live caller joining a failed poll sees that failure'; fi
if wait_for_result; then expect_count 'the joined failure still invoked agy only once' 1; else bad 'the joined failure completed'; fi



echo '== A hung agy or a leftover lock cannot block usage for good'
HUNG_CACHE=$TEMP/hung/gemini-usage.json
mkdir -p "$TEMP/hung"
cat > "$TEMP/bin/agy-hung" <<'EOF'
#!/bin/bash
trap '' TERM
echo "$$" > "$HUNG_PID"
_n=0; while [ $_n -lt 300 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ~30 s
EOF
chmod +x "$TEMP/bin/agy-hung"
output=$(HUNG_PID="$TEMP/hung/pid" GEMINI_USAGE_TIMEOUT=10 GEMINI_USAGE_FILE="$HUNG_CACHE" AGY_BIN="$TEMP/bin/agy-hung" "$USAGE" --live 2>&1)
if [[ ${output##*$'\n'} == 'STATUS=UNKNOWN REASON=timeout' ]]; then ok 'a hung agy is stopped and reported as a timeout'
else bad "a hung agy (got: ${output##*$'\n'})"; fi
if [[ ! -d $HUNG_CACHE.lock ]] && ! kill -0 "$(cat "$TEMP/hung/pid")" 2>/dev/null; then ok 'a timeout releases the lock and leaves no agy behind'
else bad 'a timeout releases the lock and leaves no agy behind'; fi
# $$ is alive but owns nothing, like a PID reused after a restart.
write_agy_json 0.31 0.60
mkdir -p "$HUNG_CACHE.lock/$$"
touch -t 202001010000 "$HUNG_CACHE.lock/$$"
output=$(GEMINI_USAGE_FILE="$HUNG_CACHE" AGY_BIN="$STUB_AGY" "$USAGE" --live 2>&1)
if [[ ${output##*$'\n'} == 'STATUS=OK' && ! -d $HUNG_CACHE.lock ]]; then ok 'an expired lock with a live PID is taken over'
else bad "an expired lock with a live PID (got: ${output##*$'\n'})"; fi

echo '== A tier with only a weekly window'
WEEKLY_CACHE=$TEMP/weekly/gemini-usage.json
mkdir -p "$TEMP/weekly"
cat > "$STUB_AGY" <<EOF
#!/bin/bash
echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"window":"weekly","remaining_fraction":0.80,"reset_time":"$WEEKLY_ISO"}]}]}}}'
EOF
for mode in --live ''; do
  output=$(GEMINI_USAGE_FILE="$WEEKLY_CACHE" "$USAGE" $mode 2>&1)
  if [[ ${output##*$'\n'} == 'STATUS=OK' && $output == *'5-hour window: none on this tier'* && $output == *'Weekly window: 20% used'* ]]; then
    ok "a weekly-only tier is read (${mode:-from the cache})"
  else bad "a weekly-only tier (${mode:-from the cache}) (got: $output)"; fi
done
cat > "$STUB_AGY" <<EOF
#!/bin/bash
echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"window":"5h","remaining_fraction":"bad","reset_time":"$PRIMARY_ISO"},{"window":"weekly","remaining_fraction":0.80,"reset_time":"$WEEKLY_ISO"}]}]}}}'
EOF
output=$(GEMINI_USAGE_FILE="$WEEKLY_CACHE" "$USAGE" --live 2>&1)
if [[ ${output##*$'\n'} == 'STATUS=UNKNOWN REASON=unreadable_usage' ]]; then ok 'a malformed 5h bucket is unreadable, not a weekly-only tier'
else bad "a malformed 5h bucket (got: ${output##*$'\n'})"; fi

# Windows: agy.exe opens the login page with rundll32, found through PATH and PATHEXT (never with `open`).
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    guard=$REPO/skills/codex/scripts/no-browser
    first=$(PATH="$guard:$PATH" where.exe rundll32 2>/dev/null | head -1 | tr -d '\r')
    if [[ $(cygpath -u "$first") -ef $guard/rundll32.bat ]]; then
      ok 'the rundll32 stand-in comes before the system one'
      if PATH="$guard:$PATH" cmd.exe //d //c rundll32 url.dll,FileProtocolHandler about:blank >/dev/null 2>&1; then
        bad 'the rundll32 stand-in refuses to open anything'
      else ok 'the rundll32 stand-in refuses to open anything'; fi
    else bad "the rundll32 stand-in comes before the system one (got: $first)"; fi ;;
esac

echo "== $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
