#!/bin/bash
# Tests gemini-run.sh with stub agy binaries.
# Never runs the real agy. bash 3.2 compatible; works with BSD and GNU tools.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
RUN=$REPO/skills/codex/scripts/gemini-run.sh
export GEMINI_RETRY=0   # retry has its own tests below; keep the single-attempt expectations exact
TEMP=$(mktemp -d); trap 'rm -rf "$TEMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }

# Isolate from real agy / user home.
export HOME="$TEMP/home"
unset GEMINI_USAGE_FILE
mkdir -p "$TEMP/bin" "$HOME"

# Also place a failing agy in PATH so gemini-usage.sh never hits any real binary.
cat > "$TEMP/bin/agy" <<'EOF'
#!/bin/bash
echo "stub PATH agy should not be called directly" >&2
exit 1
EOF
chmod +x "$TEMP/bin/agy"

stub() { printf '#!/bin/bash\nif { [ "${1:-}" = "--print" ] && [ "${2:-}" = "/usage" ]; } || [ "${1:-}" = usage ]; then if [ -n "${USAGE_MARKER:-}" ]; then : > "$USAGE_MARKER"; fi; exit 0; fi\n%s\n' "$2" > "$TEMP/bin/$1"; chmod +x "$TEMP/bin/$1"; }
stub ok '
echo "{\"event\":\"init\",\"conversation_id\":\"c1\",\"init\":{\"model\":\"gemini-4-hydrogen-low\"}}"
echo "{\"event\":\"step_update\",\"step_update\":{\"step_index\":1,\"state\":\"ACTIVE\",\"step_type\":\"agent_response\",\"text_delta\":\"2\"}}"
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"c1\",\"status\":\"SUCCESS\",\"response\":\"2\n\",\"duration_seconds\":1.0,\"num_turns\":1,\"usage\":{}}}"
exit 0'
stub denied '
echo "{\"event\":\"init\",\"conversation_id\":\"c2\"}"
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"c2\",\"status\":\"SUCCESS\",\"response\":\"\",\"denied_actions\":[{\"action\":\"command\",\"display_name\":\"Bash\"}],\"duration_seconds\":1.0,\"num_turns\":1,\"usage\":{}}}"
exit 0'
stub hang '
echo "{\"event\":\"init\",\"conversation_id\":\"c3\"}"
sleep 30
exit 0'
stub limit '
echo "{\"event\":\"init\",\"conversation_id\":\"c4\"}"
echo "ERROR: You have hit your usage limit." >&2
exit 1'
stub reslimit '
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"c5\",\"status\":\"ERROR\",\"error\":\"quota exceeded\"}}"
exit 1'
stub quotaresp '
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"c6\",\"status\":\"ERROR\",\"response\":\"I checked: no quota was used and nothing hit a rate limit.\"}}"
exit 1'
stub quotaout '
echo "{\"event\":\"step_update\",\"step_update\":{\"step_index\":1,\"state\":\"ACTIVE\",\"step_type\":\"agent_response\",\"text_delta\":\"no quota was spent\"}}"
exit 3'
stub args '
printf "%s\n" "$@" > "$ARGS_OUT"
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"c6\",\"status\":\"SUCCESS\",\"response\":\"ok\",\"duration_seconds\":0.1,\"num_turns\":1,\"usage\":{}}}"
exit 0'
stub graceful 'trap '\'': > "$TERM_MARKER"; sleep 2; exit 0'\'' TERM
: > "$READY_MARKER"
_n=0; while [ $_n -lt 600 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ends itself after ~60 s'
stub stubborn 'trap '\'': > "$TERM_MARKER"'\'' TERM
: > "$READY_MARKER"
_n=0; while [ $_n -lt 600 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ends itself after ~60 s'

export REAL_JQ
REAL_JQ=$(command -v jq) || exit 1
cat > "$TEMP/bin/jq" <<'EOF'
#!/bin/bash
: > "$JQ_MARKER"
if [[ -n ${FAIL_STATUS:-} ]]; then
  for arg in "$@"; do
    [[ $arg != "$FAIL_STATUS" ]] || exit 1
  done
fi
exec "$REAL_JQ" "$@"
EOF
chmod +x "$TEMP/bin/jq"

run_stub() {
  local name=$1 bin=$2 sb=${3:-read-only} effort=${4:-low}
  printf '# brief\n' > "$TEMP/$name.md"
  AGY_BIN="$TEMP/bin/$bin" CODEX_RUNS_DIR="$TEMP/runs-$name" CODEX_IDLE_TIMEOUT=2 CODEX_WATCHDOG_INTERVAL=1 \
    "$RUN" "$effort" "$sb" "$TEMP" "$TEMP/$name.md"
}
run_case() { # name stub -> prints "status failure"
  run_stub "$@" >/dev/null 2>&1
  jq -r '"\(.status) \(.failure)"' "$TEMP/runs-$1"/*.json
}
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

echo '== gemini-run.sh classification, result, and watchdog'
expect 'success is done with no failure'              "$(run_case a ok)"       'done null'
expect 'result file contains result.response'        "$(cat "$TEMP/a.md.result")" '2'
expect 'record has engine gemini and default model'  "$(jq -r '"\(.engine) \(.model)"' "$TEMP/runs-a"/*.json)" 'gemini gemini-4-hydrogen-low'
expect 'SUCCESS with denied_actions is failed denied' "$(run_case d denied)"   'failed denied'
run_stub d2 denied >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then ok "a denied run exits nonzero although agy exited 0 (rc=$rc)"; else bad 'a denied run exits nonzero although agy exited 0 (got rc=0)'; fi
run_stub a2 ok >/dev/null 2>&1; rc=$?
expect 'a done run exits 0' "$rc" 0
expect '"quota" in the answer text of a failed run is not a limit' "$(run_case q quotaresp)" 'failed error'
start=$(date +%s); got=$(run_case b hang); took=$(( $(date +%s) - start ))
expect 'a silent worker is stopped as stalled'       "$got"                   'failed stalled'
if [ "$took" -lt 20 ]; then ok "the watchdog stops it well before the stub's 30 s (${took}s)"; else bad "watchdog too slow (${took}s)"; fi
expect 'a usage limit on stderr is rate_limit'       "$(run_case c limit)"    'failed rate_limit'
expect 'a quota error in result is rate_limit'       "$(run_case r reslimit)" 'failed rate_limit'
expect '"quota" in agent_response is not a limit'    "$(run_case e quotaout)" 'failed error'

# Per-run tokens: agy reports usage per finished step and in total on the result event.
stub tok '
echo "{\"event\":\"init\",\"conversation_id\":\"t1\"}"
echo "{\"event\":\"step_update\",\"step_update\":{\"step_index\":1,\"state\":\"DONE\",\"step_type\":\"agent_response\",\"usage\":{\"input_tokens\":100,\"output_tokens\":10,\"thinking_tokens\":5,\"cache_read_tokens\":0,\"total_tokens\":110}}}"
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"t1\",\"status\":\"SUCCESS\",\"response\":\"ok\",\"usage\":{\"input_tokens\":13362,\"output_tokens\":261,\"thinking_tokens\":198,\"cache_read_tokens\":8992,\"total_tokens\":13623}}}"
exit 0'
stub tokpart '
echo "{\"event\":\"init\",\"conversation_id\":\"t2\"}"
echo "{\"event\":\"step_update\",\"step_update\":{\"step_index\":1,\"state\":\"DONE\",\"step_type\":\"agent_response\",\"usage\":{\"input_tokens\":100,\"output_tokens\":10,\"total_tokens\":110}}}"
echo "{\"event\":\"step_update\",\"step_update\":{\"step_index\":2,\"state\":\"ACTIVE\",\"step_type\":\"agent_response\",\"usage\":{\"input_tokens\":999,\"total_tokens\":999}}}"
echo "{\"event\":\"step_update\",\"step_update\":{\"step_index\":3,\"state\":\"DONE\",\"step_type\":\"agent_response\",\"usage\":{\"input_tokens\":50,\"output_tokens\":5,\"total_tokens\":55}}}"
exit 1'
run_case t tok >/dev/null
expect 'the record keeps the result event token usage' \
  "$(jq -c '.tokens | [.input_tokens, .output_tokens, .thinking_tokens, .cache_read_tokens, .total_tokens]' "$TEMP/runs-t"/*.json)" '[13362,261,198,8992,13623]'
expect 'the wrapper prints the total tokens' "$(run_stub t3 tok 2>/dev/null | grep -o 'tokens=[0-9?]*' | head -1)" 'tokens=13623'
run_case u tokpart >/dev/null
expect 'without a result event, tokens sum the finished steps only' \
  "$(jq -c '.tokens | [.input_tokens, .output_tokens, .total_tokens]' "$TEMP/runs-u"/*.json)" '[150,15,165]'
expect 'a run with no usage reported records tokens null' "$(jq -c '.tokens' "$TEMP/runs-a"/*.json)" 'null'

# Sleep simulation (see test_codex_run.sh): a clock jump must not count as silence.
stub sleepy '
echo "{\"event\":\"init\",\"conversation_id\":\"s1\",\"init\":{\"model\":\"gemini-4-hydrogen-low\"}}"
sleep 4
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"s1\",\"status\":\"SUCCESS\",\"response\":\"ok\\n\"}}"
exit 0'
mkdir -p "$TEMP/fakedate"
cat > "$TEMP/fakedate/date" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "+%s" ]; then
  n=$(( $(cat "$DATE_COUNTER" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$DATE_COUNTER"
  t=$(/bin/date +%s); [ "$n" -ge 2 ] && t=$(( t + 5000 )); echo "$t"
else
  exec /bin/date "$@"
fi
EOF
chmod +x "$TEMP/fakedate/date"
printf '# brief\n' > "$TEMP/slept.md"
DATE_COUNTER="$TEMP/date-counter" PATH="$TEMP/fakedate:$PATH" AGY_BIN="$TEMP/bin/sleepy" \
  CODEX_RUNS_DIR="$TEMP/runs-slept" CODEX_IDLE_TIMEOUT=8 CODEX_WATCHDOG_INTERVAL=1 \
  "$RUN" low read-only "$TEMP" "$TEMP/slept.md" >/dev/null 2>&1
expect 'a clock jump (Mac asleep) is not counted as silence' \
  "$(jq -r '"\(.status) \(.failure)"' "$TEMP/runs-slept"/*.json)" 'done null'
if ls "$TEMP"/*.stalled >/dev/null 2>&1; then bad 'stall markers left behind'; else ok 'no stall markers left behind'; fi

echo '== gemini-run.sh refreshes live usage after a run'
mkdir -p "$HOME/.claude"
now=$(date +%s)
reset=$(date -u -r "$(( now + 3600 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$(( now + 3600 ))" +%Y-%m-%dT%H:%M:%SZ)
printf '{"updated":%s,"buckets":[{"window":"5h","remaining_fraction":1,"reset_time":"%s"},{"window":"weekly","remaining_fraction":1,"reset_time":"%s"}]}\n' \
  "$now" "$reset" "$reset" > "$HOME/.claude/gemini-usage.json"
USAGE_MARKER="$TEMP/usage-after-run" run_stub usage ok >/dev/null 2>&1
if [[ -f $TEMP/usage-after-run ]]; then ok 'the trailing usage query bypasses a fresh snapshot'; else bad 'the trailing usage query bypasses a fresh snapshot'; fi

echo '== gemini-run.sh sandbox mode arguments'
export ARGS_OUT="$TEMP/args-ro.txt"
run_stub ro args read-only medium >/dev/null 2>&1
if ! grep -Fxq -- '--mode' "$TEMP/args-ro.txt" && grep -Fxq -- 'gemini-4-hydrogen-medium' "$TEMP/args-ro.txt"; then
  ok 'read-only omits --mode accept-edits and passes medium model'
else
  bad 'read-only omits --mode accept-edits and passes medium model'
fi
export ARGS_OUT="$TEMP/args-ww.txt"
run_stub ww args workspace-write high >/dev/null 2>&1
if grep -Fxq -- '--mode' "$TEMP/args-ww.txt" && grep -Fxq -- 'accept-edits' "$TEMP/args-ww.txt" && grep -Fxq -- 'gemini-4-hydrogen-high' "$TEMP/args-ww.txt"; then
  ok 'workspace-write passes --mode accept-edits and high model'
else
  bad 'workspace-write passes --mode accept-edits and high model'
fi
unset ARGS_OUT

echo '== gemini-run.sh record handling and signals'
prune_dir="$TEMP/runs-prune"
mkdir -p "$prune_dir"
printf '{"status":"running","pid":%s}\n' "$$" > "$prune_dir/001.json"
printf '{"status":"running","pid":2147483647}\n' > "$prune_dir/002.json"
printf '{"status":"done","pid":%s}\n' "$$" > "$prune_dir/003.json"
for ((i=4; i<=52; i++)); do
  printf '{"status":"done"}\n' > "$(printf '%s/%03d.json' "$prune_dir" "$i")"
done
run_stub prune ok >/dev/null 2>&1
records=("$prune_dir"/*.json)
if [[ -f $prune_dir/001.json && ! -e $prune_dir/002.json && ! -e $prune_dir/003.json &&
      -f $prune_dir/004.json && ${#records[@]} -eq 51 ]]; then
  ok 'pruning keeps the newest 50 plus an older live running record'
else
  bad 'pruning keeps the newest 50 plus an older live running record'
fi

export JQ_MARKER="$TEMP/jq.used"
if PATH="$TEMP/bin:$PATH" run_stub path ok >/dev/null 2>&1 && [[ -f $JQ_MARKER ]]; then
  ok 'record writing uses jq from PATH'
else
  bad 'record writing uses jq from PATH'
fi

check_write_failure() {
  if [[ $1 -ne 0 ]] && grep -q "failed to write final record .* (status $2)" "$3"; then
    ok "a failed $2 record write exits nonzero and reports to stderr"
  else
    bad "a failed $2 record write exits nonzero and reports to stderr"
  fi
}
PATH="$TEMP/bin:$PATH" FAIL_STATUS=done run_stub write-failure ok > /dev/null 2>"$TEMP/write-error"
check_write_failure "$?" done "$TEMP/write-error"

wait_for_file() {
  local attempt
  for ((attempt=0; attempt<100; attempt++)); do
    [[ -e $1 ]] && return 0
    sleep 0.05
  done
  return 1
}

signal_case() {
  local name=$1 worker=$2 fail_status=${3:-}
  local wrapper child record rc started elapsed attempt
  local records
  printf '# brief\n' > "$TEMP/$name.md"
  PATH="$TEMP/bin:$PATH" FAIL_STATUS="$fail_status" TERM_MARKER="$TEMP/$name.term" READY_MARKER="$TEMP/$name.ready" \
    AGY_BIN="$TEMP/bin/$worker" CODEX_RUNS_DIR="$TEMP/runs-$name" CODEX_WATCHDOG_INTERVAL=1 \
    "$RUN" low read-only "$TEMP" "$TEMP/$name.md" > /dev/null 2>"$TEMP/$name.error" &
  wrapper=$!
  for ((attempt=0; attempt<100; attempt++)); do
    records=("$TEMP/runs-$name/"*"-$wrapper.json")
    record=${records[0]}
    [[ -f $record ]] && break
    sleep 0.05
  done
  if ! wait_for_file "$TEMP/$name.ready" || ! child=$(jq -er '.pid' "$record"); then
    bad "$name worker becomes ready"
    kill -TERM "$wrapper" 2>/dev/null
    wait "$wrapper"
    return
  fi
  started=$SECONDS
  kill -TERM "$wrapper"
  if wait_for_file "$TEMP/$name.term" && kill -0 "$child" 2>/dev/null &&
    jq -e '.status == "running"' "$record" >/dev/null; then
    ok "$name worker stays recorded as running while alive after TERM"
  else
    bad "$name worker stays recorded as running while alive after TERM"
  fi
  while kill -0 "$wrapper" 2>/dev/null && (( SECONDS - started < 15 )); do
    sleep 0.1
  done
  if kill -0 "$wrapper" 2>/dev/null; then
    bad "$name wrapper exits within 15 seconds"
    kill -KILL "$child" "$wrapper" 2>/dev/null
  fi
  wait "$wrapper"
  rc=$?
  elapsed=$((SECONDS - started))
  if [[ -n $fail_status ]]; then
    check_write_failure "$rc" killed "$TEMP/$name.error"
  elif [[ $rc -eq 130 ]] && ! kill -0 "$child" 2>/dev/null &&
    jq -e '.status == "killed" and .exit_code == 130' "$record" >/dev/null; then
    ok "$name worker has exited before killed is recorded"
  else
    bad "$name worker has exited before killed is recorded"
    kill -KILL "$child" 2>/dev/null
  fi
  if [[ $worker == stubborn ]]; then
    if (( elapsed >= 9 && elapsed <= 13 )); then
      ok "a TERM-resistant worker is killed after the grace period (${elapsed}s)"
    else
      bad "a TERM-resistant worker is killed after the grace period (${elapsed}s)"
    fi
  fi
}
signal_case graceful graceful
signal_case stubborn stubborn
signal_case signal-write-failure graceful killed

echo '== gemini-run.sh retries once on stalled or auth failure'
# First call misbehaves, second succeeds (counter file per case).
stub hangonce '
n=$(( $(cat "$COUNTER" 2>/dev/null || echo 0) + 1 )); echo $n > "$COUNTER"
if [ $n -eq 1 ]; then echo "{\"event\":\"init\",\"conversation_id\":\"h1\",\"init\":{}}"; sleep 30; exit 0; fi
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"h2\",\"status\":\"SUCCESS\",\"response\":\"ok\\n\"}}"; exit 0'
stub authonce '
n=$(( $(cat "$COUNTER" 2>/dev/null || echo 0) + 1 )); echo $n > "$COUNTER"
if [ $n -eq 1 ]; then echo "Error: authentication interrupted." >&2; echo "error: authentication failed or timed out" >&2; exit 1; fi
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"a2\",\"status\":\"SUCCESS\",\"response\":\"ok\\n\"}}"; exit 0'
stub plainfail 'echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"p1\",\"status\":\"ERROR\",\"response\":\"\"}}"; echo "boom" >&2; exit 1'
retry_case() { # name stub [workdir] -> sets rc; prints "<records> <last status> <attempt1 kept?>"
  printf '# brief\n' > "$TEMP/$1.md"
  GEMINI_RETRY=1 COUNTER="$TEMP/$1.count" AGY_BIN="$TEMP/bin/$2" CODEX_RUNS_DIR="$TEMP/runs-$1" \
    CODEX_IDLE_TIMEOUT=2 CODEX_WATCHDOG_INTERVAL=1 "$RUN" low read-only "${3:-$TEMP}" "${3:-$TEMP}/$1.md" >/dev/null 2>&1
  echo $? > "$TEMP/$1.rc"
  n=$(ls "$TEMP/runs-$1"/*.json | wc -l | tr -d ' ')
  last=$(jq -rs 'sort_by(.started_at, .id) | last | "\(.status)"' "$TEMP/runs-$1"/*.json)
  kept=no; [ -f "$TEMP/$1.md.attempt1.events.jsonl" ] && kept=yes
  echo "$n $last $kept"
}
expect 'a stalled attempt is retried once and the retry succeeds' "$(retry_case rh hangonce)" '2 done yes'
expect 'a retried success exits 0' "$(cat "$TEMP/rh.rc")" 0
expect 'an auth failure is retried once and the retry succeeds' "$(retry_case ra authonce)" '2 done yes'
if command -v cygpath >/dev/null 2>&1; then
  win=$(cygpath -m "$TEMP")
  expect 'drive paths support Gemini auth retry and event redirection' "$(retry_case drive authonce "$win" | tr -d '\r')" '2 done yes'
  if jq -es --arg w "$win" 'all(.[]; .workdir == $w and .brief == ($w + "/drive.md"))' "$TEMP/runs-drive"/*.json >/dev/null; then
    ok 'drive paths survive in Gemini records'
  else bad 'drive paths survive in Gemini records'; fi
fi
expect 'a plain error is not retried' "$(retry_case rp plainfail)" '1 failed no'
if [ "$(cat "$TEMP/rp.rc")" -ne 0 ]; then ok 'a non-retried failure still exits nonzero'; else bad 'a non-retried failure still exits nonzero'; fi

echo '== gemini-run.sh resolves a symlinked workdir (macOS /var -> /private/var)'
# agy compares the resolved target path with the workspace path; a logical
# (symlinked) workspace made every write look "outside" and denied it.
stub where 'printf "%s\n" "$PWD" > "$WHERE_OUT"
echo "{\"event\":\"result\",\"result\":{\"conversation_id\":\"w1\",\"status\":\"SUCCESS\",\"response\":\"ok\\n\"}}"; exit 0'
mkdir -p "$TEMP/realdir"; ln -s "$TEMP/realdir" "$TEMP/linkdir"
if [ ! -L "$TEMP/linkdir" ]; then
  # Git Bash copies instead of linking unless Windows symlinks are enabled; nothing to resolve then.
  echo '  SKIP symlinked workdir (ln -s made a copy: no symlink support here)'
else
printf '# brief\n' > "$TEMP/realdir/w.md"
WHERE_OUT="$TEMP/where.out" AGY_BIN="$TEMP/bin/where" CODEX_RUNS_DIR="$TEMP/runs-w" CODEX_IDLE_TIMEOUT=2 CODEX_WATCHDOG_INTERVAL=1 \
  "$RUN" low workspace-write "$TEMP/linkdir" "$TEMP/linkdir/w.md" >/dev/null 2>&1
expect 'agy runs with the physical workdir as $PWD' "$(cat "$TEMP/where.out" 2>/dev/null)" "$(cd "$TEMP/realdir" && pwd -P)"
expect 'the run record keeps the workdir as given' "$(jq -r .workdir "$TEMP/runs-w"/*.json)" "$TEMP/linkdir"
fi

echo '== gemini-run.sh never opens a login tab'
printf '#!/bin/bash\necho "$1" >> "%s"\n' "$TEMP/opened" > "$TEMP/bin/open"; chmod +x "$TEMP/bin/open"
stub login 'trap '\''echo "Error: authentication interrupted." >&2; exit 1'\'' TERM
open "https://accounts.google.com/o/oauth2/auth?x=1"
_n=0; while [ $_n -lt 100 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ~10 s
exit 1'
export PATH="$TEMP/bin:$PATH"
expect 'a run that cannot sign in is recorded as a failed error' "$(run_case nl login)" 'failed error'
if [ ! -e "$TEMP/opened" ]; then ok 'the login URL never reaches the system open'; else bad 'the login URL reached the system open'; fi

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
