#!/bin/bash
# Tests colab-gpu.sh with a stub colab binary and the REAL generated Python driver.
# Never runs the real colab, never touches ~/.claude/codex-runs, no network.
# bash 3.2 compatible; works with BSD and GNU tools.
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
RUN=$REPO/skills/codex/scripts/colab-gpu.sh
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
unset CODEX_BATCH COLAB_BIN COLAB_ALLOC_TIMEOUT COLAB_PREP_SILENCE COLAB_IO_LIMIT COLAB_EXEC_GRACE
export COLAB_RETRY_WAIT=0

# Failing colab on PATH so tests fail loudly if $COLAB_BIN is ever ignored.
cat > "$TEMP/bin/colab" <<'EOF'
#!/bin/bash
echo "PATH colab should never be called when COLAB_BIN is set" >&2
exit 99
EOF
chmod +x "$TEMP/bin/colab"
export PATH="$TEMP/bin:$PATH"
# On Windows `python3` may be only the Microsoft Store shortcut; the installer's name is `python`.
if ! python3 -c '' >/dev/null 2>&1 && python -c '' >/dev/null 2>&1; then
  printf '#!/bin/bash\nexec python "$@"\n' > "$TEMP/bin/python3" && chmod +x "$TEMP/bin/python3"
fi

# Stub colab CLI: maps /content/job/... to $STUB_VM/job/... and runs the real driver for exec.
STUB_COLAB="$TEMP/bin/stub-colab"
cat > "$STUB_COLAB" <<'EOF'
#!/bin/bash
set -u
sub=${1:-}
shift || true

printf 'TIMEOUT=%s %s %s\n' "${COLAB_CLI_REQUEST_TIMEOUT:-unset}" "$sub" "$*" >> "$COLAB_LOG"
printf 'stub %s\n' "$$" >> "$COLAB_LOG.processes"

hang() {
  trap 'exit 143' TERM
  local i
  for ((i=0; i<300; i++)); do
    if [ -n "${1:-}" ]; then printf '%s\n' "$1"; fi
    sleep 0.2
  done
}

case $sub in
  new)
    session=""
    while [ $# -gt 0 ]; do
      case $1 in
        -s|--session) session=$2; shift 2 ;;
        --gpu|--tpu) shift 2 ;;
        *) shift ;;
      esac
    done
    n=$(( $(cat "$NEW_COUNTER" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$NEW_COUNTER"
    if [ "${NEW_HANG:-no}" = yes ]; then
      hang
    fi
    if [ "$n" -le "${NEW_FAIL_COUNT:-0}" ]; then
      echo "Error: Allocation refused" >&2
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
    if [ "${STUB_MODE:-run}" = hang_upload ]; then
      hang 'upload still transferring'
    fi
    case $remote_path in
      /content/job/*) ;;
      *) echo "stub-colab: upload requires /content/job/... path, got $remote_path" >&2; exit 1 ;;
    esac
    dest="$STUB_VM/${remote_path#/content/}"
    # Like the real Colab contents API (seen live): uploading into a missing directory is a 500.
    if [ ! -d "$(dirname "$dest")" ]; then
      echo "[colab] Upload failed: 500 Server Error: Internal Server Error" >&2
      exit 1
    fi
    cp "$local_path" "$dest"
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
    if grep -q 'COLAB_GPU_READY' "$remote_file"; then
      if [ "${STUB_MODE:-run}" = hang_prep ]; then
        echo 'RuntimeError: Connection was lost.' >&2
        hang
      fi
      JOB_ROOT="$STUB_VM/job" python3 "$remote_file"
      exit $?
    fi
    case ${STUB_MODE:-run} in
      run|hang_download)
        JOB_ROOT="$STUB_VM/job" python3 "$remote_file"
        exit $?
        ;;
      crash_no_marker)
        echo "Starting driver..."
        echo '[progress] done=1 total=4 s=2 stage=render'
        echo "Traceback: simulated abrupt crash"
        exit 0
        ;;
      sleep_exec)
        printf '%s\n' '@@COLAB_GPU_EXIT@@ 0' 'stream ready'
        trap ': > "${EXEC_TERM_MARKER:-/dev/null}"; exit 143' TERM
        : > "${READY_MARKER:-/dev/null}"
        _n=0; while [ $_n -lt 600 ]; do sleep 0.1; _n=$((_n+1)); done  # bounded: ends itself after ~60 s
        ;;
      hang_exec)
        # Keep emitting only filtered markers for longer than the silence limit.
        # Reuse the stub PID so SIGKILL can be tested without orphaning a child.
        exec python3 -c '
import signal
import time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
print("stream ready", flush=True)
for _ in range(8):
    print("@@COLAB_GPU_EXIT@@ 0", flush=True)
    time.sleep(0.4)
print("@@COLAB_GPU_OUT@@ 123", flush=True)
time.sleep(50)
'
        ;;
      *)
        echo "unknown STUB_MODE: ${STUB_MODE:-}" >&2
        exit 1
        ;;
    esac
    ;;
  download)
    if [ "${STUB_MODE:-run}" = hang_download ]; then
      hang
    fi
    if [ "${STUB_FAIL_DOWNLOAD:-no}" = yes ]; then
      echo "stub-colab: simulated download failure" >&2
      exit 1
    fi
    while [ $# -gt 0 ]; do
      case $1 in
        -s|--session) shift 2 ;;
        *) break ;;
      esac
    done
    remote_path=$1
    local_path=$2
    case $remote_path in
      /content/job/*) ;;
      *) echo "stub-colab: download requires /content/job/... path, got $remote_path" >&2; exit 1 ;;
    esac
    src="$STUB_VM/${remote_path#/content/}"
    cp "$src" "$local_path"
    exit 0
    ;;
  stop)
    if [ "${STUB_FAIL_STOP:-no}" = yes ]; then
      exit 1
    fi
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
  mkdir -p "$dir/runs" "$dir/vm" "$dir/src"
  echo "$dir"
}

# shellcheck source=job-live-log-test-common.sh
. "$REPO/tests/job-live-log-test-common.sh"
setup_live_log_process_checks
# shellcheck source=colab-watchdog-test-common.sh
. "$REPO/tests/colab-watchdog-test-common.sh"
setup_colab_process_checks

live_relay_pids() {
  live_log_processes "$1/out/live.log.test-pids" "$1/out/live.log"
}

for started in colab_started job_live_log_started; do
  (
    . "$(dirname "$RUN")/colab-common.sh"
    . "$(dirname "$RUN")/job-live-log.sh"
    COLAB_INTERRUPTED=yes
    LIVE_LOG_INTERRUPTED=yes
    calls=0
    on_signal() { calls=$((calls+1)); "$started"; }
    "$started"
    [ "$calls" -eq 1 ]
  ) 2>/dev/null &
  check_pid=$!
  (sleep 3; kill -KILL "$check_pid" 2>/dev/null) &
  timer=$!
  if wait "$check_pid" 2>/dev/null; then ok "$started consumes one deferred signal"
  else bad "$started consumes one deferred signal"; fi
  kill "$timer" 2>/dev/null
  wait "$timer" 2>/dev/null
done

if command -v cygpath >/dev/null 2>&1; then
  d=$(setup_case remote_paths)
  echo 'pass' > "$d/src/job.py"
  COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
    NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=crash_no_marker \
    STUB_EXEC_SCRIPT="$d/driver.py" \
    "$RUN" --pip /content/pkg "$d/src/job.py" /content/job/x >/dev/null 2>"$d/err"
  expect 'remote script argument stays literal' "$(grep '^SCRIPT_ARGS =' "$d/driver.py")" 'SCRIPT_ARGS = ["/content/job/x"]'
  expect 'remote pip path stays literal' "$(grep '^PIP_SPEC =' "$d/driver.py")" 'PIP_SPEC = "/content/pkg"'
fi

echo '== 1. Happy path: --in file + dir, args, $JOB_OUT -> --out, record done with model T4'
d=$(setup_case happy)
mkdir -p "$d/inputs/sub"
printf 'file-content\n' > "$d/inputs/alpha.txt"
printf 'dir-content\n' > "$d/inputs/sub/beta.txt"
cat > "$d/src/job.py" <<'PY'
import os
import sys

print("driver_cwd=" + os.getcwd())
in_dir = os.environ["JOB_IN"]
out_dir = os.environ["JOB_OUT"]

with open(os.path.join(in_dir, "alpha.txt")) as fh:
    alpha = fh.read().strip()
with open(os.path.join(in_dir, "sub", "beta.txt")) as fh:
    beta = fh.read().strip()

os.makedirs(os.path.join(out_dir, "nested"), exist_ok=True)
with open(os.path.join(out_dir, "summary.txt"), "w") as fh:
    fh.write(f"alpha={alpha};beta={beta};args={','.join(sys.argv[1:])}\n")
with open(os.path.join(out_dir, "nested", "artifact.txt"), "w") as fh:
    fh.write("ok\n")
print("job finished")
PY

COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=run \
  STUB_EXEC_SCRIPT="$d/driver.py" STUB_EXEC_TIMEOUT="$d/exec.timeout" \
  CODEX_BATCH="gpu-batch" \
  "$RUN" --in "$d/inputs/alpha.txt" --in "$d/inputs/sub" --out "$d/out" \
  --timeout 900 \
  "$d/src/job.py" --epochs 5 "hi world" >/dev/null 2>"$d/err"
rc=$?
expect 'happy path exits 0' "$rc" 0
expect 'live log starts with allocation and prep phases for this session' \
  "$(head -n 2 "$d/out/live.log")" \
  "$(printf 'colab: allocating T4 (session %s)\ncolab: preparing the VM' "$(cat "$d/vm/session")")"
if sed -n '3p' "$d/out/live.log" | grep -Eq '^colab: uploading inputs \([0-9]+ B\)$'; then
  ok 'live log shows the small input archive size before the running phase'
else
  bad 'live log has no input archive size'
fi
expect 'running phase precedes remote output with both markers removed' \
  "$(tail -n +4 "$d/out/live.log")" "$(printf 'colab: running\n'; grep -v '^@@COLAB_GPU_' "$d/out/colab.log")"
expect 'normal exit leaves no live-log processes' "$(live_relay_pids "$d")" ''
expect_colab_processes_gone "$d"
expect 'output summary.txt contains inputs and args' \
  "$(cat "$d/out/summary.txt" 2>/dev/null)" 'alpha=file-content;beta=dir-content;args=--epochs,5,hi world'
expect 'nested output file appears in --out' "$(cat "$d/out/nested/artifact.txt" 2>/dev/null)" 'ok'
if [ -s "$d/out/colab.log" ] && grep -q 'job finished' "$d/out/colab.log"; then
  ok 'colab.log keeps full remote output'
else
  bad 'colab.log keeps full remote output'
fi
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'happy path record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'done null 0'
expect 'happy path record engine/model/batch' \
  "$(jq -r '"\(.engine) \(.model) \(.batch)"' "$rec")" 'colab T4 gpu-batch'
expect 'happy path record brief/workdir/out' \
  "$(jq -r '"\(.brief) \(.workdir) \(.out)"' "$rec")" "$(native "$d/src/job.py") $(native "$d/src") $(native "$d/out")"
expect '--timeout 900 reaches colab exec' "$(cat "$d/exec.timeout")" 900
if grep -Fq 'JOB_ROOT' "$d/driver.py" && grep -Fq '@@COLAB_GPU_EXIT@@' "$d/driver.py" && grep -Fq '@@COLAB_GPU_OUT@@' "$d/driver.py"; then
  ok 'generated driver includes JOB_ROOT and output markers'
else
  bad 'generated driver includes JOB_ROOT and output markers'
fi
if grep -q 'TIMEOUT=300 ' "$d/colab.log" && ! grep -q 'TIMEOUT=unset' "$d/colab.log"; then
  ok 'every colab call sets COLAB_CLI_REQUEST_TIMEOUT=300'
else
  bad 'every colab call sets COLAB_CLI_REQUEST_TIMEOUT=300'
fi
if grep -q 'new -s colab-gpu-.* --gpu T4' "$d/colab.log"; then
  ok 'default accelerator passes --gpu T4'
else
  bad 'default accelerator passes --gpu T4'
fi

echo '== 1b. --pip installs packages in driver before running script'
d=$(setup_case pip)
mkdir -p "$d/fakepip/pip" "$d/out"
printf 'previous live log line\n' > "$d/out/live.log"
: > "$d/fakepip/pip/__init__.py"
cat > "$d/fakepip/pip/__main__.py" <<'PY'
import os, sys
with open(os.environ["FAKE_PIP_LOG"], "w") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
PY
printf 'print("after pip")\n' > "$d/src/job.py"
PYTHONPATH="$d/fakepip" FAKE_PIP_LOG="$d/pip.args" \
  COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=run \
  STUB_EXEC_SCRIPT="$d/driver.py" \
  "$RUN" --pip "torch numpy" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--pip run exits 0' "$?" 0
expect '--pip invokes pip install -q torch numpy' "$(cat "$d/pip.args" 2>/dev/null)" 'install -q torch numpy'
expect 'phase lines append to the existing live log' "$(head -n 1 "$d/out/live.log")" 'previous live log line'

echo '== 2. Script exits 3 -> runner exits 3, record failed/error, exit_code 3, outputs still downloaded'
d=$(setup_case exit3)
cat > "$d/src/fail.py" <<'PY'
import os, sys
with open(os.path.join(os.environ["JOB_OUT"], "partial.txt"), "w") as fh:
    fh.write("before-exit\n")
print("failing with 3")
sys.exit(3)
PY
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=run \
  "$RUN" "$d/src/fail.py" >/dev/null 2>"$d/err"
rc=$?
expect 'script exit 3 -> runner exits 3' "$rc" 3
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'exit 3 record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'failed error 3'
default_out="$d/src/fail.colab-out"
expect 'default --out path receives outputs written before exit 3' \
  "$(cat "$default_out/partial.txt" 2>/dev/null)" 'before-exit'
expect 'default --out path keeps colab.log' \
  "$(grep -c 'failing with 3' "$default_out/colab.log" 2>/dev/null)" 1

echo '== 3. exec exits 0 without exit marker (crash) -> exit 1, failure error, log kept'
d=$(setup_case nomarker)
printf 'print("hi")\n' > "$d/src/job.py"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=crash_no_marker \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
expect 'missing marker exits 1' "$rc" 1
expect 'failure leaves no live-log processes' "$(live_relay_pids "$d")" ''
expect_colab_processes_gone "$d"
expect 'failure ends stderr with last progress' \
  "$(tail -n 1 "$d/err")" 'last progress: render · 1/4 · 25% · ETA 0:06'
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'missing marker record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'failed error 1'
if grep -q 'simulated abrupt crash' "$d/out/colab.log" && grep -q 'simulated abrupt crash' "$d/err"; then
  ok 'missing marker keeps colab.log and prints last lines to stderr'
else
  bad 'missing marker keeps colab.log and prints last lines to stderr'
fi

echo '== 3b. download failure -> failure error, nonzero exit, colab.log kept'
d=$(setup_case dlfail)
printf 'print("ran ok")\n' > "$d/src/job.py"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=run STUB_FAIL_DOWNLOAD=yes \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
if [ "$rc" -ne 0 ]; then ok "download failure exits nonzero (rc=$rc)"; else bad 'download failure exits nonzero (got 0)'; fi
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'download failure record status/failure' \
  "$(jq -r '"\(.status) \(.failure)"' "$rec")" 'failed error'
if grep -q 'ran ok' "$d/out/colab.log"; then
  ok 'download failure still keeps colab.log'
else
  bad 'download failure still keeps colab.log'
fi

echo '== 4. colab new hangs with COLAB_ALLOC_TIMEOUT=2 -> 4 attempts, stop each, no_gpu, <30s'
d=$(setup_case hangnew)
printf 'print("never reached")\n' > "$d/src/job.py"
t0=$(date +%s)
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" NEW_HANG=yes COLAB_ALLOC_TIMEOUT=2 \
  STUB_VM="$d/vm" \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
t1=$(date +%s)
elapsed=$((t1 - t0))
if [ "$rc" -ne 0 ]; then ok "hanging new exits nonzero (rc=$rc)"; else bad 'hanging new exits nonzero (got 0)'; fi
expect 'hanging new made 4 new attempts' "$(grep -c ' new ' "$d/colab.log")" 4
created=$(sed -n 's/.* new -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
expect 'each timed-out new is followed by stop -s colab-gpu-<pid>' \
  "$(grep -c " stop -s $created\$" "$d/colab.log")" 4
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'hanging new record status/failure' \
  "$(jq -r '"\(.status) \(.failure)"' "$rec")" 'failed no_gpu'
if [ "$elapsed" -ge 6 ] && [ "$elapsed" -lt 25 ]; then
  ok "hanging new finished promptly via 2s watchdog (elapsed=${elapsed}s)"
else
  bad "hanging new timing unexpected (elapsed=${elapsed}s, expected 6..24s)"
fi
expect_colab_processes_gone "$d"

echo '== 6. SIGTERM during exec -> stop called, record killed, exit 130'
d=$(setup_case sigterm)
printf 'print("hi")\n' > "$d/src/job.py"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=sleep_exec \
  READY_MARKER="$d/ready" EXEC_TERM_MARKER="$d/exec.term" \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err" &
runner_pid=$!
ready=no
for ((i=0; i<100; i++)); do
  if [ -e "$d/ready" ] && grep -q 'stream ready' "$d/out/live.log" 2>/dev/null; then
    ready=yes
    break
  fi
  sleep 0.05
done
expect 'runner reaches exec before SIGTERM' "$ready" yes
expect 'running record contains the absolute live log path' \
  "$(jq -r '"\(.status) \(.live_log)"' "$d/runs"/*.json)" "running $(native "$d/out/live.log")"
expect_live_log_running "$d/out/live.log.test-pids" "$d/out/live.log"
expect 'running live log has phases, no upload phase or exit marker' "$(cat "$d/out/live.log")" \
  "$(printf 'colab: allocating T4 (session colab-gpu-%s)\ncolab: preparing the VM\ncolab: running\nstream ready' "$runner_pid")"
kill -TERM "$runner_pid"
wait "$runner_pid"
rc=$?
expect 'SIGTERM leaves no live-log processes' "$(live_relay_pids "$d")" ''
expect_colab_processes_gone "$d"
expect 'SIGTERM exits 130' "$rc" 130
expect 'exec child received SIGTERM' "$( [ -e "$d/exec.term" ] && echo yes || echo no )" yes
created_sess=$(sed -n 's/.* new -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
stopped_sess=$(sed -n 's/.* stop -s \([^ ]*\).*/\1/p' "$d/colab.log" | head -n 1)
if [ -n "$created_sess" ] && [ "$created_sess" = "$stopped_sess" ] && [ "$created_sess" = "colab-gpu-$runner_pid" ]; then
  ok "SIGTERM stops exact created session ($created_sess)"
else
  bad "SIGTERM stops exact created session (created='$created_sess', stopped='$stopped_sess', runner=$runner_pid)"
fi
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'SIGTERM record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'killed killed 130'

echo '== 7. Accelerator flags and validation (--tpu V5E1, --cpu, --gpu X1, conflicting, missing script)'
d=$(setup_case tpu)
printf 'print("tpu")\n' > "$d/src/job.py"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=run \
  "$RUN" --tpu V5E1 --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--tpu V5E1 exits 0' "$?" 0
if grep -q 'new -s colab-gpu-.* --tpu V5E1$' "$d/colab.log"; then
  ok '--tpu V5E1 passes --tpu V5E1 to colab new'
else
  bad '--tpu V5E1 passes --tpu V5E1 to colab new'
fi
expect '--tpu V5E1 records model V5E1' "$(jq -r '.model' "$d/runs"/*.json)" 'V5E1'

d=$(setup_case cpu)
printf 'print("cpu")\n' > "$d/src/job.py"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE=run \
  "$RUN" --cpu --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--cpu exits 0' "$?" 0
if grep -qE 'new -s colab-gpu-[0-9]+$' "$d/colab.log"; then
  ok '--cpu passes no accelerator flag to colab new'
else
  bad '--cpu passes no accelerator flag to colab new'
fi
expect '--cpu records model CPU' "$(jq -r '.model' "$d/runs"/*.json)" 'CPU'

d=$(setup_case badgpu)
printf 'print("x")\n' > "$d/src/job.py"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  "$RUN" --gpu X1 "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--gpu X1 exits 2' "$?" 2
if [ ! -e "$d/colab.log" ] && [ -z "$(ls "$d/runs")" ]; then
  ok '--gpu X1 makes zero colab calls and writes no run record'
else
  bad '--gpu X1 makes zero colab calls and writes no run record'
fi

d=$(setup_case conflict)
printf 'print("x")\n' > "$d/src/job.py"
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  "$RUN" --gpu T4 --tpu V5E1 "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--gpu T4 --tpu V5E1 exits 2' "$?" 2
if [ ! -e "$d/colab.log" ] && [ -z "$(ls "$d/runs")" ]; then
  ok 'conflicting accelerator flags make zero colab calls'
else
  bad 'conflicting accelerator flags make zero colab calls'
fi

d=$(setup_case missingscript)
COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
  "$RUN" "$d/src/does-not-exist.py" >/dev/null 2>"$d/err"
expect 'missing script exits 2' "$?" 2
if [ ! -e "$d/colab.log" ] && [ -z "$(ls "$d/runs")" ]; then
  ok 'missing script makes zero colab calls'
else
  bad 'missing script makes zero colab calls'
fi

echo '== 8. Hung prep, job and transfers terminate and finalize the run'
for name in prep job kill-job upload download; do
  d=$(setup_case "hang-$name")
  printf 'print("ran ok")\n' > "$d/src/job.py"
  args=()
  step=$name
  mode="hang_$step"
  reason='no output for 2s'
  max_seconds=7
  case $step in
    job)
      mode=sleep_exec
      ;;
    kill-job)
      mode=hang_exec
      step=job
      max_seconds=16
      ;;
    upload|download)
      reason='exceeded 2s wall-clock limit'
      if [ "$step" = upload ]; then
        args=(--in "$d/src/job.py")
        step='input upload'
      fi
      ;;
  esac
  t0=$(date +%s)
  COLAB_BIN="$STUB_COLAB" CODEX_RUNS_DIR="$d/runs" COLAB_LOG="$d/colab.log" \
    NEW_COUNTER="$d/new.count" STUB_VM="$d/vm" STUB_MODE="$mode" \
    COLAB_PREP_SILENCE=2 COLAB_EXEC_GRACE=1 COLAB_IO_LIMIT=2 \
    "$RUN" --timeout 1 --out "$d/out" ${args[@]+"${args[@]}"} "$d/src/job.py" >/dev/null 2>"$d/err"
  rc=$?
  elapsed=$(($(date +%s) - t0))
  expect_colab_stall "$d" colab-gpu "$rc" "$elapsed" "$max_seconds" "$step" "$reason" "$d/out/live.log"
  case $step in
    prep)
      expect 'prep log shows the current phase before the stall' \
        "$(sed -n '2p' "$d/out/live.log")" 'colab: preparing the VM'
      if grep -Fq 'after: RuntimeError: Connection was lost.' "$d/err"; then
        ok 'prep stall reports the connection error'
      else
        bad 'prep stall lost the connection error'
      fi
      ;;
    job)
      expect 'job stall leaves no live-log processes' "$(live_relay_pids "$d")" ''
      if [ "$name" = kill-job ]; then
        expect 'filtered markers reset the silence timer and stay out of the live log' \
          "$(tail -n 1 "$d/out/colab.log") / $(sed -n '4p' "$d/out/live.log")" '@@COLAB_GPU_OUT@@ 123 / stream ready'
      fi
      ;;
  esac
done

echo '== 9. stop --all and foreign session names never appear in any stub log'
stop_violation=no
for log in "$TEMP"/case-*/colab.log; do
  [ -e "$log" ] || continue
  if grep -q -- '--all' "$log"; then
    stop_violation=yes
    bad "--all appeared in $log"
  fi
  if grep ' stop ' "$log" | grep -qvE 'TIMEOUT=300 stop -s colab-gpu-[0-9]+$'; then
    stop_violation=yes
    bad "unexpected stop call in $log"
  fi
done
if [ "$stop_violation" = no ]; then
  ok 'no test ever called stop --all or stopped any other session'
fi

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
