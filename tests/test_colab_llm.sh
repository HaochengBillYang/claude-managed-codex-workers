#!/bin/bash
# Tests colab-llm.sh with a stub colab binary.
# Never runs the real colab, never touches ~/.claude/codex-runs, no network.
# bash 3.2 compatible; works with BSD and GNU tools.
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
RUN=$REPO/skills/codex/scripts/colab-llm.sh
TEMP=$(mktemp -d)
trap 'rm -rf "$TEMP"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

# Records hold native paths (C:/...) on Windows, and jq.exe there ends lines with CRLF.
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m -- "$1"; else printf '%s\n' "$1"; fi; }
. "$REPO/skills/codex/scripts/portable.sh"

export HOME="$TEMP/home"
mkdir -p "$TEMP/bin" "$HOME"
unset CODEX_BATCH COLAB_LLM_MODEL COLAB_BIN
unset COLAB_ALLOC_TIMEOUT COLAB_IO_LIMIT COLAB_EXEC_GRACE
export COLAB_LLM_RETRY_WAIT=0

# Failing colab on PATH so tests fail loudly if $COLAB_BIN is ever ignored.
cat > "$TEMP/bin/colab" <<'EOF'
#!/bin/bash
echo "PATH colab should never be called when COLAB_BIN is set" >&2
exit 99
EOF
chmod +x "$TEMP/bin/colab"
export PATH="$TEMP/bin:$PATH"

# Stub colab CLI that logs every invocation and fakes new/upload/exec/download/stop.
STUB_COLAB="$TEMP/bin/stub-colab"
cat > "$STUB_COLAB" <<'EOF'
#!/bin/bash
set -u
sub=${1:-}
shift || true

# Record subcommand, args, and request timeout env var.
printf 'TIMEOUT=%s %s %s\n' "${COLAB_CLI_REQUEST_TIMEOUT:-unset}" "$sub" "$*" >> "$COLAB_LOG"
printf 'stub %s\n' "$$" >> "$COLAB_LOG.processes"

case $sub in
  new)
    session=""
    while [ $# -gt 0 ]; do
      case $1 in
        -s|--session) session=$2; shift 2 ;;
        --gpu) shift 2 ;;
        *) shift ;;
      esac
    done
    n=$(( $(cat "$NEW_COUNTER" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$NEW_COUNTER"
    if [ "${NEW_HANG:-no}" = yes ]; then
      trap 'exit 143' TERM
      _n=0; while [ $_n -lt 300 ]; do sleep 0.2; _n=$((_n+1)); done  # bounded: ends itself after ~60 s
    fi
    if [ "$n" -le "${NEW_FAIL_COUNT:-0}" ]; then
      if [ $((n % 2)) -eq 1 ]; then
        echo "Error: Allocation refused (precondition failed)" >&2
      else
        echo "Error: Read timed out" >&2
      fi
      exit 1
    fi
    printf '%s\n' "$session" > "$STUB_VM/session"
    exit 0
    ;;
  upload)
    while [ $# -gt 0 ]; do
      case $1 in
        -s|--session) shift 2 ;;
        *) break ;;
      esac
    done
    local_path=$1
    remote_path=$2
    mkdir -p "$STUB_VM"
    cp "$local_path" "$STUB_VM/$remote_path"
    exit 0
    ;;
  exec)
    remote_file=""
    exec_timeout=""
    while [ $# -gt 0 ]; do
      case $1 in
        -s|--session) shift 2 ;;
        -f|--file) remote_file=$2; shift 2 ;;
        --timeout) exec_timeout=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ -n "$remote_file" ] && [ -f "$remote_file" ] && [ -n "${STUB_EXEC_SCRIPT:-}" ]; then
      cp "$remote_file" "$STUB_EXEC_SCRIPT"
    fi
    if [ -n "${STUB_EXEC_TIMEOUT:-}" ]; then
      printf '%s\n' "$exec_timeout" > "$STUB_EXEC_TIMEOUT"
    fi
    # The runner embeds its input as IN_B64 in the script and reads answers from marked stdout lines.
    mkdir -p "$STUB_VM"
    sed -n 's/^IN_B64 = "\(.*\)"$/\1/p' "$remote_file" | jq -Rr '@base64d' | tr -d '\r' > "$STUB_VM/in.jsonl"
    mark() { printf 'noise before\n@@COLAB_LLM_OUT@@ %s\n' "$(printf '%s' "$1" | base64 | tr -d '\n')"; }
    case ${STUB_MODE:-ok} in
      ok)
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          mark "$(jq -c '{id: .id, response: ("ans:" + (.id | tostring)), eval_tokens: 12, seconds: 0.4}' <<<"$line")"
        done < "$STUB_VM/in.jsonl"
        exit 0
        ;;
      partial)
        idx=0
        while IFS= read -r line; do
          idx=$((idx + 1))
          if [ "$idx" -eq 2 ]; then
            mark "$(jq -c '{id: .id, error: "model timeout"}' <<<"$line")"
          else
            mark "$(jq -c '{id: .id, response: ("ans:" + (.id | tostring)), eval_tokens: 7, seconds: 0.2}' <<<"$line")"
          fi
        done < "$STUB_VM/in.jsonl"
        exit 0
        ;;
      crash_rc0)
        # Seen live: the remote script crashed but colab exec still exited 0.
        mark "$(head -1 "$STUB_VM/in.jsonl" | jq -c '{id: .id, response: "first", eval_tokens: 1, seconds: 0.1}')"
        echo "FileNotFoundError: [Errno 2] No such file or directory"
        exit 0
        ;;
      fail_exec)
        echo '[progress] done=1 total=3 s=2 stage=answer'
        echo "remote kernel died mid-run" >&2
        exit 1
        ;;
      sleep_exec|hang_exec)
        if [ "$STUB_MODE" = hang_exec ]; then
          mark '{"id":"p1","response":"first"}'
        else
          printf '%s\n' '@@COLAB_LLM_OUT@@ unused'
        fi
        printf '%s\n' 'stream ready'
        trap ': > "${EXEC_TERM_MARKER:-/dev/null}"; exit 143' TERM
        : > "${READY_MARKER:-/dev/null}"
        _n=0; while [ $_n -lt 600 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ends itself after ~60 s
        ;;
      *)
        echo "unknown STUB_MODE: ${STUB_MODE:-}" >&2
        exit 1
        ;;
    esac
    ;;
  download)
    while [ $# -gt 0 ]; do
      case $1 in
        -s|--session) shift 2 ;;
        *) break ;;
      esac
    done
    remote_path=$1
    local_path=$2
    cp "$STUB_VM/$remote_path" "$local_path"
    exit 0
    ;;
  stop)
    exit 0
    ;;
  *)
    echo "unexpected colab subcommand: $sub" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$STUB_COLAB"

setup_case() {
  local name=$1
  local dir="$TEMP/case-$name"
  rm -rf "$dir"
  mkdir -p "$dir/runs" "$dir/vm"
  echo "$dir"
}

# shellcheck source=job-live-log-test-common.sh
. "$REPO/tests/job-live-log-test-common.sh"
setup_live_log_process_checks
# shellcheck source=colab-watchdog-test-common.sh
. "$REPO/tests/colab-watchdog-test-common.sh"
setup_colab_process_checks

live_relay_pids() {
  live_log_processes "$1/out.jsonl.live.log.test-pids" "$1/out.jsonl.live.log"
}

echo '== 1. Happy path: 3 prompts -> 3 answers in order, record done/null, exit 0'
d=$(setup_case happy)
cat > "$d/in.jsonl" <<'EOF'
{"id":"p1","prompt":"First question"}
{"id":"p2","prompt":"Second question","system":"Be concise"}
{"id":"p3","prompt":"Third question"}
EOF
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d/vm" STUB_MODE=ok \
  STUB_EXEC_SCRIPT="$d/remote.py" STUB_EXEC_TIMEOUT="$d/exec.timeout" \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
expect 'happy path exits 0' "$rc" 0
expect 'live log starts with phases followed by output without answer markers' \
  "$(cat "$d/out.jsonl.live.log")" \
  "$(printf 'colab: allocating T4 (session %s)\ncolab: preparing the VM\ncolab: running\nnoise before\nnoise before\nnoise before' "$(cat "$d/vm/session")")"
expect 'normal exit leaves no live-log processes' "$(live_relay_pids "$d")" ''
expect_colab_processes_gone "$d"
expect 'happy path writes 3 lines to out.jsonl' "$(wc -l < "$d/out.jsonl" | tr -d ' ')" 3
expect 'happy path preserves order and fields' \
  "$(jq -c '[.id, .response, .eval_tokens, .seconds]' "$d/out.jsonl" | tr '\n' '|')" \
  '["p1","ans:p1",12,0.4]|["p2","ans:p2",12,0.4]|["p3","ans:p3",12,0.4]|'
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'happy path record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'done null 0'
expect 'happy path record engine/model/batch/counts' \
  "$(jq -r '"\(.engine) \(.model) \(.batch) \(.prompts) \(.answered)"' "$rec")" 'colab qwen3:14b adhoc 3 3'
expect 'happy path record includes the allocated accelerator' "$(jq -r '.accelerator' "$rec")" T4
expect 'happy path record brief and workdir' \
  "$(jq -r '"\(.brief) \(.workdir)"' "$rec")" "$(native "$d/in.jsonl") $(native "$d")"
if grep -q 'TIMEOUT=300 ' "$d/colab.log" && ! grep -q 'TIMEOUT=unset' "$d/colab.log"; then
  ok 'every colab call sets COLAB_CLI_REQUEST_TIMEOUT=300'
else
  bad 'every colab call sets COLAB_CLI_REQUEST_TIMEOUT=300'
fi
expect 'default exec timeout is 1800' "$(cat "$d/exec.timeout")" 1800
if grep -q 'stop -s colab-llm-' "$d/colab.log" && ! grep -q -- '--all' "$d/colab.log"; then
  ok 'happy path stops its named session and never uses --all'
else
  bad 'happy path stops its named session and never uses --all'
fi
if grep -Fq 'apt-get' "$d/remote.py" && grep -Fq 'zstd' "$d/remote.py" && \
   grep -Fq 'https://ollama.com/install.sh' "$d/remote.py" && \
   grep -Fq 'OLLAMA_KEEP_ALIVE' "$d/remote.py" && \
   grep -Fq '127.0.0.1:11434' "$d/remote.py" && \
   grep -Fq '/api/version' "$d/remote.py" && \
   grep -Fq '/api/chat' "$d/remote.py" && \
   grep -Fq '0.2' "$d/remote.py" && grep -Fq '8192' "$d/remote.py" && \
   grep -Fq 'flush=True' "$d/remote.py"; then
  ok 'generated remote.py includes setup, Ollama API, options, and flushed output'
else
  bad 'generated remote.py includes setup, Ollama API, options, and flushed output'
fi

echo '== 2. Invalid input line -> exit 2, no colab call at all'
d=$(setup_case badjson)
printf '{"id":"p1","prompt":"ok"}\n{not valid json\n{"id":"p3","prompt":"ok"}\n' > "$d/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
expect 'invalid JSON line exits 2' "$rc" 2
if grep -q 'line 2' "$d/err"; then
  ok 'invalid JSON error message names line 2'
else
  bad "invalid JSON error message names line 2 (got: $(cat "$d/err"))"
fi
if [ ! -e "$d/colab.log" ] && [ -z "$(ls "$d/runs")" ]; then
  ok 'invalid JSON makes no colab calls and writes no run record'
else
  bad 'invalid JSON makes no colab calls and writes no run record'
fi

d2=$(setup_case missingprompt)
printf '{"id":"p1","prompt":"ok"}\n{"id":"p2"}\n' > "$d2/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d2/runs" COLAB_LOG="$d2/colab.log" \
  "$RUN" "$d2/in.jsonl" "$d2/out.jsonl" >/dev/null 2>"$d2/err"
rc=$?
expect 'missing prompt exits 2' "$rc" 2
if grep -q 'line 2' "$d2/err" && [ ! -e "$d2/colab.log" ]; then
  ok 'missing prompt names line 2 and makes no colab calls'
else
  bad 'missing prompt names line 2 and makes no colab calls'
fi

d3=$(setup_case missingid)
printf '{"prompt":"no id"}\n' > "$d3/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d3/runs" COLAB_LOG="$d3/colab.log" \
  "$RUN" "$d3/in.jsonl" "$d3/out.jsonl" >/dev/null 2>"$d3/err"
rc=$?
expect 'missing id exits 2' "$rc" 2
if grep -q 'line 1' "$d3/err" && [ ! -e "$d3/colab.log" ]; then
  ok 'missing id names line 1 and makes no colab calls'
else
  bad 'missing id names line 1 and makes no colab calls'
fi

echo '== 3. Allocation refused twice then OK -> succeeds, 3 new calls'
d=$(setup_case retryok)
printf '{"id":"p1","prompt":"hi"}\n' > "$d/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=2 STUB_VM="$d/vm" STUB_MODE=ok \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
expect 'retry success exits 0' "$rc" 0
expect 'retry success made 3 new calls' "$(grep -c ' new ' "$d/colab.log")" 3
expect 'retry success record is done/null' \
  "$(jq -r '"\(.status) \(.failure)"' "$d/runs"/*.json)" 'done null'

echo '== 4. Allocation always refused -> failure no_gpu, exit nonzero, no stop of other names'
d=$(setup_case nogpu)
printf '{"id":"p1","prompt":"hi"}\n' > "$d/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=99 STUB_VM="$d/vm" \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
if [ "$rc" -ne 0 ]; then ok "no_gpu exits nonzero (rc=$rc)"; else bad 'no_gpu exits nonzero (got 0)'; fi
expect 'no_gpu record status/failure' \
  "$(jq -r '"\(.status) \(.failure)"' "$d/runs"/*.json)" 'failed no_gpu'
expect 'no_gpu retried 3 times (4 new calls)' "$(grep -c ' new ' "$d/colab.log")" 4
if ! grep ' stop ' "$d/colab.log" | grep -qv ' stop -s colab-llm-' && ! grep -q -- '--all' "$d/colab.log"; then
  ok 'no_gpu does not call stop on other sessions or --all'
else
  bad 'no_gpu does not call stop on other sessions or --all'
fi
created=$(grep ' new ' "$d/colab.log" | head -1 | sed -n 's/.* -s \([^ ]*\).*/\1/p')
expect 'each failed new is followed by a stop of that same session (timed-out new may exist server-side)' \
  "$(grep -c " stop -s $created\$" "$d/colab.log")" 4

echo '== 5. One prompt errors remotely -> others kept, failure partial, exit nonzero'
d=$(setup_case partial)
cat > "$d/in.jsonl" <<'EOF'
{"id":"p1","prompt":"one"}
{"id":"p2","prompt":"two"}
{"id":"p3","prompt":"three"}
EOF
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d/vm" STUB_MODE=partial \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
if [ "$rc" -ne 0 ]; then ok "partial failure exits nonzero (rc=$rc)"; else bad 'partial failure exits nonzero (got 0)'; fi
expect 'partial failure keeps all 3 lines in out.jsonl' \
  "$(jq -c '{id, has_resp: has("response"), error: (.error // null)}' "$d/out.jsonl" | tr '\n' '|')" \
  '{"id":"p1","has_resp":true,"error":null}|{"id":"p2","has_resp":false,"error":"model timeout"}|{"id":"p3","has_resp":true,"error":null}|'
expect 'partial failure record status/failure/counts' \
  "$(jq -r '"\(.status) \(.failure) \(.prompts) \(.answered)"' "$d/runs"/*.json)" 'failed partial 3 2'

echo '== 6. Exec fails mid-run -> stop -s colab-llm-<pid> still called, never --all'
d=$(setup_case failexec)
printf '{"id":"p1","prompt":"hi"}\n' > "$d/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d/vm" STUB_MODE=fail_exec \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
if [ "$rc" -ne 0 ]; then ok "exec failure exits nonzero (rc=$rc)"; else bad 'exec failure exits nonzero (got 0)'; fi
expect 'failure leaves no live-log processes' "$(live_relay_pids "$d")" ''
expect_colab_processes_gone "$d"
expect 'failure ends stderr with last progress' \
  "$(tail -n 1 "$d/err")" 'last progress: answer · 1/3 · 33% · ETA 0:04'
expect 'exec failure record status/failure' \
  "$(jq -r '"\(.status) \(.failure)"' "$d/runs"/*.json)" 'failed error'
created_sess=$(sed -n 's/.* new -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
stopped_sess=$(sed -n 's/.* stop -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
if [ -n "$created_sess" ] && [ "$created_sess" = "$stopped_sess" ]; then
  ok "exec failure stops exact created session ($created_sess)"
else
  bad "exec failure stops exact created session (created='$created_sess', stopped='$stopped_sess')"
fi
if ! grep -q -- '--all' "$d/colab.log"; then
  ok 'stop --all never appears in the log'
else
  bad 'stop --all never appears in the log'
fi

echo '== 7. SIGTERM during exec -> stop called, record status killed'
d=$(setup_case sigterm)
printf '{"id":"p1","prompt":"hi"}\n' > "$d/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d/vm" STUB_MODE=sleep_exec \
  READY_MARKER="$d/ready" EXEC_TERM_MARKER="$d/exec.term" \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err" &
runner_pid=$!

ready=no
for ((i=0; i<100; i++)); do
  if [ -e "$d/ready" ] && grep -q 'stream ready' "$d/out.jsonl.live.log" 2>/dev/null; then
    ready=yes
    break
  fi
  sleep 0.05
done
expect 'runner reaches exec before SIGTERM' "$ready" yes
expect 'running record contains the absolute live log path' \
  "$(jq -r '"\(.status) \(.live_log)"' "$d/runs"/*.json)" "running $(native "$d/out.jsonl.live.log")"
expect_live_log_running "$d/out.jsonl.live.log.test-pids" "$d/out.jsonl.live.log"
expect 'running live log includes phases and omits the answer marker' "$(cat "$d/out.jsonl.live.log")" \
  "$(printf 'colab: allocating T4 (session colab-llm-%s)\ncolab: preparing the VM\ncolab: running\nstream ready' "$runner_pid")"
kill -TERM "$runner_pid"
wait "$runner_pid"
rc=$?
expect 'SIGTERM leaves no live-log processes' "$(live_relay_pids "$d")" ''
expect_colab_processes_gone "$d"
if [ "$rc" -ne 0 ]; then ok "SIGTERM exits nonzero (rc=$rc)"; else bad 'SIGTERM exits nonzero (got 0)'; fi
expect 'exec child received SIGTERM' "$( [ -e "$d/exec.term" ] && echo yes || echo no )" yes
created_sess=$(sed -n 's/.* new -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
stopped_sess=$(sed -n 's/.* stop -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
if [ -n "$created_sess" ] && [ "$created_sess" = "$stopped_sess" ] && [ "$created_sess" = "colab-llm-$runner_pid" ]; then
  ok "SIGTERM stops exact created session ($created_sess)"
else
  bad "SIGTERM stops exact created session (created='$created_sess', stopped='$stopped_sess', runner=$runner_pid)"
fi
expect 'SIGTERM record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$d/runs"/*.json)" 'killed killed 130'

echo '== 8. --model/--think and COLAB_LLM_MODEL precedence reach the remote side'
if command -v cygpath >/dev/null 2>&1; then
  d=$(setup_case remote_model)
  echo '{"id":"p1","prompt":"/content/job/x"}' > "$d/in.jsonl"
  COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
    NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d/vm" STUB_MODE=ok \
    STUB_EXEC_SCRIPT="$d/remote.py" STUB_EXEC_TIMEOUT="$d/exec.timeout" \
    "$RUN" --model /content/model "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
  expect 'remote model stays literal' "$(grep '^MODEL =' "$d/remote.py")" 'MODEL = "/content/model"'
fi

d=$(setup_case envmodel)
printf '{"id":"p1","prompt":"hi"}\n' > "$d/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  COLAB_LLM_MODEL="gemma3:12b" CODEX_BATCH="bulk-text" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d/vm" STUB_MODE=ok \
  STUB_EXEC_SCRIPT="$d/remote.py" STUB_EXEC_TIMEOUT="$d/exec.timeout" \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
if grep -Fq 'MODEL = "gemma3:12b"' "$d/remote.py" && grep -Fq 'THINK = False' "$d/remote.py"; then
  ok 'COLAB_LLM_MODEL sets remote MODEL with THINK = False by default'
else
  bad 'COLAB_LLM_MODEL sets remote MODEL with THINK = False by default'
fi
expect 'CODEX_BATCH is recorded' "$(jq -r '.batch' "$d/runs"/*.json)" 'bulk-text'

d2=$(setup_case climodel)
printf '{"id":"p1","prompt":"hi"}\n' > "$d2/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d2/runs" COLAB_LOG="$d2/colab.log" \
  COLAB_LLM_MODEL="gemma3:12b" \
  NEW_COUNTER="$d2/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d2/vm" STUB_MODE=ok \
  STUB_EXEC_SCRIPT="$d2/remote.py" STUB_EXEC_TIMEOUT="$d2/exec.timeout" \
  "$RUN" --model "llama3.3:70b" --think --timeout 900 "$d2/in.jsonl" "$d2/out.jsonl" >/dev/null 2>"$d2/err"
if grep -Fq 'MODEL = "llama3.3:70b"' "$d2/remote.py" && grep -Fq 'THINK = True' "$d2/remote.py"; then
  ok '--model overrides COLAB_LLM_MODEL and --think sets THINK = True in remote script'
else
  bad '--model overrides COLAB_LLM_MODEL and --think sets THINK = True in remote script'
fi
expect '--timeout 900 reaches colab exec' "$(cat "$d2/exec.timeout")" 900
expect 'record stores overridden model' "$(jq -r '.model' "$d2/runs"/*.json)" 'llama3.3:70b'

echo '== 9. Remote crash but colab exec exits 0 (seen live) -> answers kept, missing ones marked, failure partial'
d=$(setup_case crash)
cat > "$d/in.jsonl" <<'EOF'
{"id":"p1","prompt":"one"}
{"id":"p2","prompt":"two"}
EOF
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_FAIL_COUNT=0 STUB_VM="$d/vm" STUB_MODE=crash_rc0 \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
if [ "$rc" -ne 0 ]; then ok "crash with exec rc 0 still exits nonzero (rc=$rc)"; else bad 'crash with exec rc 0 still exits nonzero (got 0)'; fi
expect 'crash keeps the answer it got and marks the missing id' \
  "$(jq -c '{id, response: (.response // null), err: (.error // "" | startswith("no answer"))}' "$d/out.jsonl" | tr '\n' '|')" \
  '{"id":"p1","response":"first","err":false}|{"id":"p2","response":null,"err":true}|'
expect 'crash record status/failure/counts' \
  "$(jq -r '"\(.status) \(.failure) \(.prompts) \(.answered)"' "$d/runs"/*.json)" 'failed partial 2 1'
if grep -q 'FileNotFoundError' "$d/err"; then ok 'crash shows the remote error on stderr'; else bad 'crash shows the remote error on stderr'; fi

echo '== 10. Duplicate ids -> exit 2 before any colab call'
d=$(setup_case dup)
printf '{"id":"a","prompt":"x"}\n{"id":"a","prompt":"y"}\n' > "$d/in.jsonl"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
expect 'duplicate ids exit 2' "$?" 2
if [ ! -s "$d/colab.log" ] && grep -q 'duplicate id' "$d/err"; then ok 'duplicate ids: no colab call, clear message'; else bad 'duplicate ids: no colab call, clear message'; fi

echo '== 11. Hanging colab new with COLAB_ALLOC_TIMEOUT=2 -> no_gpu after retries, own-session stops only'
d=$(setup_case hangnew)
printf '{"id":"p1","prompt":"hi"}\n' > "$d/in.jsonl"
t0=$(date +%s)
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_HANG=yes COLAB_ALLOC_TIMEOUT=2 STUB_VM="$d/vm" \
  "$RUN" "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
t1=$(date +%s)
elapsed=$((t1 - t0))
if [ "$rc" -ne 0 ]; then ok "hanging new exits nonzero (rc=$rc)"; else bad 'hanging new exits nonzero (got 0)'; fi
expect 'hanging new record status/failure' \
  "$(jq -r '"\(.status) \(.failure)"' "$d/runs"/*.json)" 'failed no_gpu'
expect 'hanging new made 4 new attempts' "$(grep -c ' new ' "$d/colab.log")" 4
created=$(sed -n 's/.* new -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
expect 'each timed-out new is followed by own-session stop' \
  "$(grep -c " stop -s $created\$" "$d/colab.log")" 4
if ! grep ' stop ' "$d/colab.log" | grep -qv " stop -s $created\$" && ! grep -q -- '--all' "$d/colab.log"; then
  ok 'hanging new stops own session only and never --all'
else
  bad 'hanging new stops own session only and never --all'
fi
if [ "$elapsed" -ge 6 ] && [ "$elapsed" -lt 25 ]; then
  ok "hanging new finished promptly via 2s watchdog (elapsed=${elapsed}s)"
else
  bad "hanging new timing unexpected (elapsed=${elapsed}s, expected 6..24s)"
fi
expect_colab_processes_gone "$d"

echo '== 12. Hanging job exec exits 124, preserves its log and stops its own session'
d=$(setup_case hang-exec)
printf '{"id":"p1","prompt":"hi"}\n{"id":"p2","prompt":"next"}\n' > "$d/in.jsonl"
t0=$(date +%s)
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=hang_exec \
  EXEC_TERM_MARKER="$d/exec.term" COLAB_EXEC_GRACE=1 \
  "$RUN" --timeout 1 "$d/in.jsonl" "$d/out.jsonl" >/dev/null 2>"$d/err"
rc=$?
elapsed=$(($(date +%s) - t0))
expect_colab_stall "$d" colab-llm "$rc" "$elapsed" 7 job 'no output for 2s' "$d/out.jsonl.live.log"
expect 'stalled job leaves no live-log processes' "$(live_relay_pids "$d")" ''
expect 'stalled job preserves the remote output log' "$(cat "$d/out.jsonl.log")" "$(printf 'noise before\nstream ready')"
expect 'stalled job saves the first answer and marks the second as missing' \
  "$(jq -c '[.id, (.response // (.error | startswith("no answer")))]' "$d/out.jsonl" | tr '\n' '|')" \
  '["p1","first"]|["p2",true]|'
expect 'stalled exec child received SIGTERM' "$( [ -e "$d/exec.term" ] && echo yes || echo no )" yes

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
