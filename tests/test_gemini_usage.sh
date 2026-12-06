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
    nogroups) echo '{"status":"SUCCESS","command":{"name":"usage","data":{}}}' ;;
    unknown)  echo "unknown command: usage" >&2; exit 2 ;;
    help)     echo "Usage: agy [options] [prompt]" ;;
  esac
elif [ "\$1" = --print ] && [ "\$2" = /usage ]; then echo "\$reply"
else echo '{"status":"SUCCESS","response":"answered as a prompt"}'
fi
EOF
chmod +x "$STUB_AGY"
calls() { cat "$CALLS" 2>/dev/null | tr '\n' ';'; }

: > "$CALLS"
output=$(USAGE_MODE=nogroups AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=unreadable_usage" && $(calls) == '|usage --json;' ]]; then
  ok 'a usage reply without buckets is unreadable, with no --print fallback'
else
  bad "usage reply without buckets (got: ${output##*$'\n'}; calls: $(calls))"
fi

for mode in unknown help; do
  : > "$CALLS"
  output=$(USAGE_MODE=$mode AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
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
  output=$(PATH=$NOJQ_PATH LOCALAPPDATA=$TEMP/no-localappdata USAGE_MODE=unknown AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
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
      output=$(PATH=$NOJQ_PATH LOCALAPPDATA=$TEMP/la USAGE_MODE=unknown AGY_BIN="$STUB_AGY" "$USAGE" 2>&1)
      if [[ ${output##*$'\n'} == STATUS=OK* ]]; then
        ok 'a winget jq.exe outside PATH is found'
      else
        bad "winget jq outside PATH (got: ${output##*$'\n'})"
      fi
    fi ;;
esac

echo "== $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
