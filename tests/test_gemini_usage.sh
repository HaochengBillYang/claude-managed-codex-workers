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
unset CODEX_SQUEEZE_MAX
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
chmod +x "$TEMP/bin/date" || exit 1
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
  if output=$(AGY_BIN="$STUB_AGY" "$USAGE" 2>&1) && [[ ${output##*$'\n'} == "$expected" ]]; then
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
output=$(AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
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
output=$(AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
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
output=$(AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=unreadable_usage" ]]; then
  ok 'missing buckets produces STATUS=UNKNOWN REASON=unreadable_usage'
else
  bad "missing buckets (got: ${output##*$'\n'})"
fi

echo '== A failed sign-in never opens a browser tab'
# The real agy calls `open <login URL>` through PATH, then waits 60 s. A recording `open` stands in for
# the system one, so a regression is recorded here and never reaches a real browser.
printf '#!/bin/bash\necho "$1" >> "%s"\n' "$TEMP/opened" > "$TEMP/bin/open"
chmod +x "$TEMP/bin/open"
cat > "$STUB_AGY" <<'EOF'
#!/bin/bash
trap 'echo "Error: authentication interrupted." >&2; exit 1' TERM
echo "Authentication required. Please visit the URL to log in:" >&2
open 'https://accounts.google.com/o/oauth2/auth?x=1'
_n=0; while [ $_n -lt 100 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ~10 s
exit 1
EOF
chmod +x "$STUB_AGY"
started=$SECONDS
output=$(AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
took=$((SECONDS - started))
if [[ ! -e $TEMP/opened ]]; then ok 'the login URL never reaches the system open'
else bad 'the login URL reached the system open'; fi
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=not_signed_in" ]]; then ok 'a blocked login reports not_signed_in'
else bad "a blocked login (got: ${output##*$'\n'})"; fi
if [[ $took -lt 5 ]]; then ok 'a blocked login ends at once'; else bad "a blocked login took ${took}s"; fi

echo "== $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
