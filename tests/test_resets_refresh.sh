#!/bin/bash
set -u
set -o pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
REFRESH=$REPO/skills/codex/scripts/codex-resets-refresh.sh
temp_root=${TMPDIR:-/tmp}
TEMP=$(mktemp -d "${temp_root%/}/codex-resets-test.XXXXXX") || exit 1
trap 'rm -rf -- "$TEMP"' EXIT
PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check() {
  local description=$1 output
  shift
  if output=$("$@" 2>&1); then
    ok "$description"
  else
    bad "$description"
    if [[ -n $output ]]; then printf '%s\n' "$output"; fi
  fi
}

cat > "$TEMP/codex stub" <<'STUB' || exit 1
#!/bin/bash
if [[ -n ${RESETS_TEST_ENTERED:-} ]]; then
  : > "$RESETS_TEST_ENTERED"
fi
if [[ -n ${RESETS_TEST_GATE:-} ]]; then
  for ((attempt=0; attempt<100; attempt++)); do
    [[ -f "$RESETS_TEST_GATE" ]] && break
    sleep 0.05
  done
  [[ -f "$RESETS_TEST_GATE" ]] || exit 1
fi
cat > "$RESETS_TEST_REQUESTS" || exit 1
[[ $# -eq 1 && $1 == app-server ]] || exit 1
jq -es '[.[].method] == ["initialize", "initialized", "account/rateLimits/read"]' "$RESETS_TEST_REQUESTS" >/dev/null || exit 1
case $RESETS_TEST_RESPONSE in
  valid)
    printf '%s\n' '{"id":1,"jsonrpc":"2.0","result":{}}'
    printf '%s\n' '{"id":2,"jsonrpc":"2.0","result":{"rateLimitResetCredits":{"availableCount":2,"credits":[{"title":"Later reset","expiresAt":1735776000,"status":"available"},{"title":"Used reset","expiresAt":1735603200,"status":"redeemed"},{"title":"Earlier reset","expiresAt":1735689600,"status":"available"}]}}}'
    ;;
  empty)
    printf '%s\n' '{"id":2,"jsonrpc":"2.0","result":{"rateLimitResetCredits":{"availableCount":0,"credits":[]}}}'
    ;;
  reordered)
    printf '%s\n' 'not JSON' '{"id":20,"result":{"rateLimitResetCredits":{"availableCount":20}}}' \
      '   { "jsonrpc": "2.0", "result": {"rateLimitResetCredits":{"availableCount":3}}, "id": 2 }'
    ;;
  captured|non_codex|null_window|no_resets|bad_resets|no_id)
    result='{"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":2,"windowDurationMins":300,"resetsAt":1797681434},"secondary":{"usedPercent":21,"windowDurationMins":10080,"resetsAt":1798159871},"credits":{"hasCredits":false,"unlimited":false,"balance":"0"},"individualLimit":null,"spendControlReached":false,"planType":"plus","rateLimitReachedType":null},"rateLimitResetCredits":{"availableCount":0}}'
    case $RESETS_TEST_RESPONSE in
      non_codex) result=$(jq '.rateLimits.limitId = "premium" | .rateLimitResetCredits.availableCount = 4' <<<"$result") ;;
      null_window) result=$(jq '.rateLimits.secondary = null | .rateLimitResetCredits.availableCount = 5' <<<"$result") ;;
      no_resets) result=$(jq 'del(.rateLimitResetCredits) | .rateLimits.primary.usedPercent = 7' <<<"$result") ;;
      bad_resets) result=$(jq '.rateLimitResetCredits.availableCount = "invalid" | .rateLimits.primary.usedPercent = 8' <<<"$result") ;;
      no_id) result=$(jq 'del(.rateLimits.limitId) | .rateLimits.primary.usedPercent = 9' <<<"$result") ;;
    esac
    jq -cn --argjson result "$result" '{id:2,result:$result}'
    ;;
  invalid_expiry)
    printf '%s\n' '{"id":2,"result":{"rateLimitResetCredits":{"availableCount":1,"credits":[{"expiresAt":"invalid","status":"available"}]}}}'
    ;;
  missing)
    printf '%s\n' '{"id":1,"jsonrpc":"2.0","result":{}}' '{"jsonrpc":"2.0","method":"account/rateLimits/updated"}'
    ;;
  garbage)
    printf '%s\n' 'not JSON' '{"id":2,this is malformed'
    ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$TEMP/codex stub" || exit 1
mkdir "$TEMP/cache" || exit 1
export HOME="$TEMP/home" CODEX_BIN="$TEMP/codex stub" CODEX_RESETS_FILE="$TEMP/cache/resets.json"
export CODEX_LIMITS_FILE="$TEMP/cache/limits.json" RESETS_TEST_REQUESTS="$TEMP/requests.jsonl"
export CODEX_RESETS_WAIT=0 TZ=UTC0

refresh_status() {
  local expected=$1 status=0
  RESETS_TEST_RESPONSE=$2 "$REFRESH" || status=$?
  if [[ $status != "$expected" ]]; then
    printf 'Expected exit %s, got %s\n' "$expected" "$status"
    return 1
  fi
}

no_temp_files() (
  shopt -s dotglob nullglob
  local_entries=("$TEMP/cache/"*)
  for entry in "${local_entries[@]}"; do
    case $entry in "$CODEX_RESETS_FILE"|"$CODEX_RESETS_FILE.attempt"|"$CODEX_LIMITS_FILE") ;; *) echo "Unexpected entry: $entry"; return 1;; esac
  done
)

echo '== Resets refresh'
printf '%s\n' '{"available":99,"credits":[]}' > "$TEMP/original.json" || exit 1
cp "$TEMP/original.json" "$CODEX_RESETS_FILE" || exit 1
ln "$CODEX_RESETS_FILE" "$TEMP/old-cache-link" || exit 1

check 'a valid answer exits 0' refresh_status 0 valid
check 'the cache contains two credits with the earliest expiry date' jq -e '
  .available == 2 and .expires == "2025-01-01" and
  .credits == [
    {"title":"Later reset","expiresAt":1735776000,"status":"available"},
    {"title":"Earlier reset","expiresAt":1735689600,"status":"available"}
  ]
' "$CODEX_RESETS_FILE"
check 'the refresh replaces the cache without rewriting the old file' \
  cmp "$TEMP/original.json" "$TEMP/old-cache-link"
check 'the refresh leaves no temporary files' no_temp_files

check 'a zero-credit answer exits 0' refresh_status 0 empty
check 'the cache contains zero credits, an empty array and a null expiry' jq -e '
  .available == 0 and .credits == [] and has("expires") and .expires == null
' "$CODEX_RESETS_FILE"

cp "$CODEX_RESETS_FILE" "$TEMP/before-missing.json" || exit 1
check 'an answer without id 2 exits 1' refresh_status 1 missing
check 'an answer without id 2 leaves the existing cache unchanged' \
  cmp "$TEMP/before-missing.json" "$CODEX_RESETS_FILE"
check 'garbage output exits 1' refresh_status 1 garbage

check 'the response matches numeric id 2 despite whitespace and key order' refresh_status 0 reordered
check 'the cache uses id 2 instead of id 20' jq -e '.available == 3' "$CODEX_RESETS_FILE"

overlapping_refresh() {
  local first status=0 attempt
  RESETS_TEST_ENTERED="$TEMP/first-entered" RESETS_TEST_RESPONSE=valid \
    RESETS_TEST_GATE="$TEMP/first-release" "$REFRESH" &
  first=$!
  for ((attempt=0; attempt<100; attempt++)); do
    [[ -f "$TEMP/first-entered" ]] && break
    sleep 0.05
  done
  if [[ ! -f "$TEMP/first-entered" ]]; then
    wait "$first"
    return 1
  fi
  RESETS_TEST_ENTERED="$TEMP/second-entered" refresh_status 0 empty || status=1
  : > "$TEMP/first-release"
  wait "$first" || status=1
  [[ $status == 0 && ! -e "$TEMP/second-entered" ]]
}
check 'an overlapping refresh exits 0 without starting the app-server' overlapping_refresh
check 'the first refresh writes the cache' jq -e '.available == 2' "$CODEX_RESETS_FILE"
check 'the lock is gone after the first refresh' no_temp_files

stale_refresh() {
  local dead_pid
  (exit 0) &
  dead_pid=$!
  wait "$dead_pid" || return 1
  mkdir -p "$CODEX_RESETS_FILE.lock/$dead_pid" || return 1
  refresh_status 0 empty &&
    jq -e '.available == 0' "$CODEX_RESETS_FILE" &&
    no_temp_files
}
check 'a refresh takes over a stale lock and removes it on exit' stale_refresh

transform_fails() { ! RESETS_TEST_RESPONSE=invalid_expiry "$REFRESH"; }
cp "$CODEX_RESETS_FILE" "$TEMP/before-write-failure.json" || exit 1
check 'a failed jq transformation exits nonzero' transform_fails
check 'a failed jq transformation leaves no temporary files' no_temp_files
check 'a failed jq transformation preserves the cache' cmp "$TEMP/before-write-failure.json" "$CODEX_RESETS_FILE"

mkdir "$TEMP/failing-tools" || exit 1
printf '%s\n' '#!/bin/bash' 'if [[ ${!#} == *.attempt ]]; then exec /bin/mv "$@"; fi' 'exit 1' > "$TEMP/failing-tools/mv" || exit 1
chmod +x "$TEMP/failing-tools/mv" || exit 1
PATH="$TEMP/failing-tools:$PATH" check 'a failed rename exits 1' refresh_status 1 valid
check 'a failed rename leaves no temporary files' no_temp_files
check 'a failed rename preserves the cache' cmp "$TEMP/before-write-failure.json" "$CODEX_RESETS_FILE"

echo '== Live limits from the same response'
check 'the captured response is accepted' refresh_status 0 captured
check 'the captured limits are converted to the snake_case snapshot shape' jq -e '
  .limit_id == "codex" and .primary == {used_percent:2,window_minutes:300,resets_at:1797681434} and
  .secondary == {used_percent:21,window_minutes:10080,resets_at:1798159871} and
  .credits == {has_credits:false,unlimited:false,balance:"0"} and .plan_type == "plus" and
  .rate_limit_reached_type == null and .source == "app-server" and (.updated | type == "number")
' "$CODEX_LIMITS_FILE"
check 'the same response also writes the zero-reset count' jq -e '.available == 0' "$CODEX_RESETS_FILE"
cp "$CODEX_LIMITS_FILE" "$TEMP/limits-before.json"
ln "$CODEX_LIMITS_FILE" "$TEMP/limits-old-link"
check 'a non-codex limit response still writes resets' refresh_status 0 non_codex
check 'non-codex limits preserve the old cache' cmp "$TEMP/limits-before.json" "$CODEX_LIMITS_FILE"
check 'resets from the non-codex response were written' jq -e '.available == 4' "$CODEX_RESETS_FILE"
check 'a null window still writes resets' refresh_status 0 null_window
check 'null-window limits preserve the old cache' cmp "$TEMP/limits-before.json" "$CODEX_LIMITS_FILE"
check 'resets from the null-window response were written' jq -e '.available == 5' "$CODEX_RESETS_FILE"
cp "$CODEX_RESETS_FILE" "$TEMP/resets-before.json"
check 'missing resets still allow live limits to be written' refresh_status 0 no_resets
check 'missing resets preserve the old resets' cmp "$TEMP/resets-before.json" "$CODEX_RESETS_FILE"
check 'live limits from that response were written' jq -e '.primary.used_percent == 7' "$CODEX_LIMITS_FILE"
check 'limits replace the old cache atomically' cmp "$TEMP/limits-before.json" "$TEMP/limits-old-link"
check 'malformed resets still allow live limits to be written' refresh_status 0 bad_resets
check 'malformed resets preserve the old resets' cmp "$TEMP/resets-before.json" "$CODEX_RESETS_FILE"
check 'live limits from the malformed-resets response were written' jq -e '.primary.used_percent == 8' "$CODEX_LIMITS_FILE"
check 'an absent limitId is accepted' refresh_status 0 no_id
check 'the absent-id response writes limits' jq -e '.primary.used_percent == 9 and .limit_id == null' "$CODEX_LIMITS_FILE"
check 'no temporary files remain after writing both caches' no_temp_files

hung_app_server() {
  local pid
  cat > "$TEMP/codex-hung" <<'EOF'
#!/bin/bash
trap '' TERM
echo "$$" > "$HUNG_PID"
_n=0; while [ $_n -lt 300 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ~30 s
: > "$HUNG_PID.ended"
EOF
  chmod +x "$TEMP/codex-hung"
  ! HUNG_PID="$TEMP/hung.pid" CODEX_USAGE_TIMEOUT=10 CODEX_BIN="$TEMP/codex-hung" "$REFRESH" || return 1
  pid=$(cat "$TEMP/hung.pid") || return 1
  # It must have been stopped, not have ended by itself.
  [ ! -e "$TEMP/hung.pid.ended" ] && ! kill -0 "$pid" 2>/dev/null && [ ! -d "$CODEX_RESETS_FILE.lock" ]
}
check 'a hung app-server is stopped and releases the lock' hung_app_server

echo "== $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
