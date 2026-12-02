#!/bin/bash
# Tests kaggle-gpu.sh with a stub kaggle binary and the REAL generated entry script.
# Never runs the real kaggle, keychain, ~/.claude/codex-runs, or the network.
# bash 3.2 compatible; works with BSD and GNU tools.
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
RUN=$REPO/skills/codex/scripts/kaggle-gpu.sh
TEMP_BASE=${TMPDIR:-/tmp}
TEMP_BASE=${TEMP_BASE%/}
TEMP=$(mktemp -d "$TEMP_BASE/kaggle-gpu-test.XXXXXX")
TEMP=$(cd "$TEMP" && pwd)
trap 'rm -rf -- "$TEMP"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

export HOME="$TEMP/home"
mkdir -p "$TEMP/bin" "$HOME"
unset CODEX_BATCH KAGGLE_BIN KAGGLE_USERNAME KAGGLE_API_TOKEN KAGGLE_TOKEN_CMD
unset KAGGLE_POLL KAGGLE_WAIT_TIMEOUT
export KAGGLE_TOKEN_CMD="echo test-token"
export KAGGLE_POLL=0

# Failing kaggle on PATH so tests fail loudly if $KAGGLE_BIN is ever ignored.
cat > "$TEMP/bin/kaggle" <<'EOF'
#!/bin/bash
echo "PATH kaggle should never be called when KAGGLE_BIN is set" >&2
exit 99
EOF
chmod +x "$TEMP/bin/kaggle"
export PATH="$TEMP/bin:$PATH"

# Stub kaggle CLI:
# - config view -> returns testuser unless STUB_CONFIG_FAIL=yes
# - quota -> returns STUB_QUOTA_JSON
# - kernels push -> copies folder to $STUB_VM/pushed
# - kernels status -> queued -> running -> complete (or error / hang per STUB_STATUS_MODE)
# - kernels output -> runs REAL pushed entry.py locally with python3 and JOB_ROOT/JOB_WORK into $STUB_VM
# - kernels logs -f -> streams stub output and blocks for up to 60s
# - kernels delete -> logs
STUB_KAGGLE="$TEMP/bin/stub-kaggle"
cat > "$STUB_KAGGLE" <<'EOF'
#!/bin/bash
set -u

token_ok=no
if [ "${KAGGLE_API_TOKEN:-}" = "test-token" ]; then
  token_ok=yes
fi
printf 'TOKEN=%s %s\n' "$token_ok" "$*" >> "$KAGGLE_LOG"

if [ "$token_ok" != yes ] && [ "${STUB_REQUIRE_TOKEN:-yes}" = yes ]; then
  echo "Authentication required to call the Kaggle API." >&2
  exit 1
fi

sub=${1:-}
shift || true

case $sub in
  config)
    if [ "${1:-}" = "view" ]; then
      if [ "${STUB_CONFIG_FAIL:-no}" = yes ]; then
        echo "Authentication required to call the Kaggle API." >&2
        exit 1
      fi
      cat <<'CFG'
Configuration values from /Users/test/.kaggle
- username: testuser
- auth_method: api_token
- path: /Users/test/.kaggle
CFG
      exit 0
    fi
    echo "unexpected config subcommand: $*" >&2
    exit 1
    ;;
  quota)
    if [ -n "${STUB_QUOTA_JSON:-}" ]; then
      printf '%s\n' "$STUB_QUOTA_JSON"
    else
      printf '%s\n' '[{"resource":"GPU","used":"8.50h","remaining":"21.50h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]'
    fi
    exit 0
    ;;
  kernels)
    ksub=${1:-}
    shift || true
    case $ksub in
      push)
        folder=""
        while [ $# -gt 0 ]; do
          case $1 in
            -p) folder=$2; shift 2 ;;
            -t|--accelerator) shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -z "$folder" ] || [ ! -f "$folder/kernel-metadata.json" ]; then
          echo "stub-kaggle: missing kernel folder or metadata" >&2
          exit 1
        fi
        rm -rf -- "$STUB_VM/pushed"
        mkdir -p -- "$STUB_VM/pushed"
        cp -R -- "$folder"/. "$STUB_VM/pushed/"
        exit 0
        ;;
      status)
        kernel_id=${1:-}
        n=$(( $(cat "$STUB_VM/status.count" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$STUB_VM/status.count"
        case ${STUB_STATUS_MODE:-normal} in
          hang)
            if [ -n "${READY_MARKER:-}" ]; then
              : > "$READY_MARKER"
            fi
            printf '%s has status "KernelWorkerStatus.QUEUED"\n' "$kernel_id"
            exit 0
            ;;
          error)
            if [ "$n" -eq 1 ]; then
              printf '%s has status "KernelWorkerStatus.QUEUED"\n' "$kernel_id"
            else
              printf '%s has status "KernelWorkerStatus.ERROR"\n' "$kernel_id"
            fi
            exit 0
            ;;
          cancelled)
            if [ "$n" -eq 1 ]; then
              printf '%s has status "KernelWorkerStatus.RUNNING"\n' "$kernel_id"
            else
              printf '%s has status "KernelWorkerStatus.CANCEL_ACKNOWLEDGED"\n' "$kernel_id"
            fi
            exit 0
            ;;
          normal)
            if [ "$n" -eq 1 ]; then
              printf '%s has status "KernelWorkerStatus.QUEUED"\n' "$kernel_id"
            elif [ "$n" -eq 2 ]; then
              printf '%s has status "KernelWorkerStatus.RUNNING"\n' "$kernel_id"
            else
              printf '%s has status "KernelWorkerStatus.COMPLETE"\n' "$kernel_id"
            fi
            exit 0
            ;;
          *)
            echo "unknown STUB_STATUS_MODE: ${STUB_STATUS_MODE:-}" >&2
            exit 1
            ;;
        esac
        ;;
      output)
        kernel_id=${1:-}
        shift || true
        dest=""
        while [ $# -gt 0 ]; do
          case $1 in
            -p) dest=$2; shift 2 ;;
            *) shift ;;
          esac
        done
        mkdir -p -- "$dest"
        slug=${kernel_id#*/}
        if [ "${STUB_OUTPUT_MODE:-run}" = "no_exit_code" ]; then
          printf 'KernelWorkerStatus.ERROR\nTraceback: simulated remote crash before exit file\n' > "$dest/$slug.log"
          exit 0
        fi
        code_file=$(jq -r '.code_file' "$STUB_VM/pushed/kernel-metadata.json")
        mkdir -p -- "$STUB_VM/job_root" "$STUB_VM/job_work"
        (
          unset KAGGLE_API_TOKEN
          JOB_ROOT="$STUB_VM/job_root" JOB_WORK="$STUB_VM/job_work" \
            python3 "$STUB_VM/pushed/$code_file" > "$STUB_VM/job_work/$slug.log" 2>&1
        )
        rc=$?
        if [ "$rc" -ne 0 ]; then
          echo "stub-kaggle: entry script exited nonzero ($rc)" >&2
          exit "$rc"
        fi
        cp -R -- "$STUB_VM/job_work"/. "$dest/"
        exit 0
        ;;
      logs)
        if [ "${1:-}" = -f ]; then
          printf '%s\n' "$$" >> "$STUB_VM/log-follower.test-pids"
          printf '%s\n' 'stream started' '[progress] done=2 total=5 s=3 stage=render' \
            '@@KAGGLE_JOB_EXIT@@ 0' 'stream ready'
          sleeper=
          trap 'kill "${sleeper:-$!}" 2>/dev/null; wait "${sleeper:-$!}" 2>/dev/null; exit 143' TERM
          sleep 60 >/dev/null 2>&1 &
          sleeper=$!
          wait "$sleeper"
          exit 0
        fi
        kernel_id=${1:-}
        printf 'Kernel logs for %s\n' "$kernel_id"
        exit 0
        ;;
      delete)
        if [ "${STUB_FAIL_DELETE:-no}" = yes ]; then
          exit 1
        fi
        exit 0
        ;;
      *)
        echo "unexpected kernels subcommand: $ksub" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    echo "unexpected kaggle subcommand: $sub" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$STUB_KAGGLE"

setup_case() {
  local name=$1
  local dir="$TEMP/case-$name"
  rm -rf -- "$dir"
  mkdir -p -- "$dir/runs" "$dir/vm" "$dir/src"
  echo "$dir"
}

# shellcheck source=job-live-log-test-common.sh
. "$REPO/tests/job-live-log-test-common.sh"
setup_live_log_process_checks

live_relay_pids() {
  live_log_processes "$1/out/live.log.test-pids" "$1/out/live.log"
}

live_follower_pids() {
  live_log_processes "$1/vm/log-follower.test-pids" "$STUB_KAGGLE kernels logs -f "
}

echo '== 1. Happy path: --in file + dir, args, $JOB_OUT -> --out, T4x2, private, deleted, no token leaked'
d=$(setup_case happy)
mkdir -p "$d/inputs/sub"
printf 'file-content\n' > "$d/inputs/alpha.txt"
printf 'dir-content\n' > "$d/inputs/sub/beta.txt"
cat > "$d/src/job.py" <<'PY'
import os
import sys

print("driver_cwd=" + os.getcwd())
print("token_in_env=" + ("yes" if "KAGGLE_API_TOKEN" in os.environ else "no"))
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

KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" CODEX_BATCH="gpu-batch" \
  "$RUN" --in "$d/inputs/alpha.txt" --in "$d/inputs/sub" --out "$d/out" \
  --timeout 900 \
  "$d/src/job.py" --epochs 5 "hi world" >/dev/null 2>"$d/err"
rc=$?
expect 'happy path exits 0' "$rc" 0
live_content=$(cat "$d/out/live.log")
live_streamed=$(printf '%s\n' "$live_content" | grep -v '^kaggle: ' || true)
expect 'live log has streamed lines and no exit marker' \
  "$live_streamed" "$(printf 'stream started\n[progress] done=2 total=5 s=3 stage=render\nstream ready')"
queued_count=$(grep -c '^kaggle: queued, waiting for a GPU (since [0-9][0-9]:[0-9][0-9])$' "$d/out/live.log" || true)
running_count=$(grep -c '^kaggle: running on T4x2 (queued [0-9][0-9]*m)$' "$d/out/live.log" || true)
expect 'live log has exactly one queued status line' "$queued_count" 1
expect 'live log has exactly one running status line' "$running_count" 1
queued_line=$(grep -n '^kaggle: queued, waiting for a GPU (since ' "$d/out/live.log" | head -n 1 | cut -d: -f1)
running_line=$(grep -n '^kaggle: running on ' "$d/out/live.log" | head -n 1 | cut -d: -f1)
if [ -n "$queued_line" ] && [ -n "$running_line" ] && [ "$queued_line" -lt "$running_line" ]; then
  ok 'live log records queued before running'
else
  bad "live log records queued before running (queued=$queued_line running=$running_line)"
fi
expect 'normal exit leaves no live-log processes' "$(live_relay_pids "$d"; live_follower_pids "$d")" ''
expect 'output summary.txt contains inputs and args' \
  "$(cat "$d/out/summary.txt" 2>/dev/null)" 'alpha=file-content;beta=dir-content;args=--epochs,5,hi world'
expect 'nested output file appears in --out' "$(cat "$d/out/nested/artifact.txt" 2>/dev/null)" 'ok'
if [ -s "$d/out/kaggle.log" ] && grep -q 'job finished' "$d/out/kaggle.log" && grep -q 'token_in_env=no' "$d/out/kaggle.log"; then
  ok 'kaggle.log keeps remote output and KAGGLE_API_TOKEN is absent from job env'
else
  bad 'kaggle.log keeps remote output and KAGGLE_API_TOKEN is absent from job env'
fi
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'happy path record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'done null 0'
expect 'happy path record engine/model/batch' \
  "$(jq -r '"\(.engine) \(.model) \(.batch)"' "$rec")" 'kaggle T4x2 gpu-batch'
expect 'happy path record quota' "$(jq -r '.quota' "$rec")" 'ok'
expect 'happy path record brief/workdir/out' \
  "$(jq -r '"\(.brief) \(.workdir) \(.out)"' "$rec")" "$d/src/job.py $d/src $d/out"

kernel_id=$(jq -r '.kernel' "$rec")
slug=${kernel_id#*/}
if [ "${#slug}" -le 50 ] && printf '%s' "$slug" | grep -qE '^cc-job-[0-9]{8}-[0-9]{6}-[0-9]+$'; then
  ok "kernel slug format valid and <= 50 chars ($kernel_id)"
else
  bad "kernel slug format invalid ($kernel_id)"
fi

meta="$d/vm/pushed/kernel-metadata.json"
expect 'metadata is_private true' "$(jq -r '.is_private' "$meta")" 'true'
expect 'metadata enable_gpu true' "$(jq -r '.enable_gpu' "$meta")" 'true'
expect 'metadata enable_internet true' "$(jq -r '.enable_internet' "$meta")" 'true'
expect 'metadata id equals kernel' "$(jq -r '.id' "$meta")" "$kernel_id"
expect 'metadata title equals slug' "$(jq -r '.title' "$meta")" "$slug"

if grep -q -- "kernels push .* -t 900 --accelerator NvidiaTeslaT4" "$d/kaggle.log"; then
  ok 'push passes -t 900 and --accelerator NvidiaTeslaT4'
else
  bad 'push passes -t 900 and --accelerator NvidiaTeslaT4'
fi
if grep -q -- "kernels delete $kernel_id -y" "$d/kaggle.log"; then
  ok 'kernel is deleted after outputs download'
else
  bad 'kernel is deleted after outputs download'
fi
if ! grep -rn "test-token" "$d/vm/pushed" "$d/out" "$d/runs" >/dev/null 2>&1; then
  ok 'API token never appears in pushed folder, out dir, or run record'
else
  bad 'API token leaked into pushed folder, out dir, or run record'
fi
if ! grep -q 'TOKEN=no' "$d/kaggle.log"; then
  ok 'every kaggle CLI call received KAGGLE_API_TOKEN'
else
  bad 'some kaggle CLI call missed KAGGLE_API_TOKEN'
fi

echo '== 1b. --pip installs packages in entry script before running user script'
d=$(setup_case pip)
mkdir -p "$d/fakepip/pip"
: > "$d/fakepip/pip/__init__.py"
cat > "$d/fakepip/pip/__main__.py" <<'PY'
import os, sys
with open(os.environ["FAKE_PIP_LOG"], "w") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
PY
printf 'print("after pip")\n' > "$d/src/job.py"
PYTHONPATH="$d/fakepip" FAKE_PIP_LOG="$d/pip.args" \
  KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" \
  "$RUN" --pip "torch numpy" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--pip run exits 0' "$?" 0
expect '--pip invokes pip install -q torch numpy' "$(cat "$d/pip.args" 2>/dev/null)" 'install -q torch numpy'

echo '== 2. Script exits 3 -> runner exits 3, record failed/error, outputs still delivered'
d=$(setup_case exit3)
cat > "$d/src/fail.py" <<'PY'
import os, sys
with open(os.path.join(os.environ["JOB_OUT"], "partial.txt"), "w") as fh:
    fh.write("before-exit\n")
print("failing with 3")
sys.exit(3)
PY
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" \
  "$RUN" "$d/src/fail.py" >/dev/null 2>"$d/err"
rc=$?
expect 'script exit 3 -> runner exits 3' "$rc" 3
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'exit 3 record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'failed error 3'
default_out="$d/src/fail.kaggle-out"
expect 'default --out path receives outputs written before exit 3' \
  "$(cat "$default_out/partial.txt" 2>/dev/null)" 'before-exit'
expect 'default --out path keeps kaggle.log' \
  "$(grep -c 'failing with 3' "$default_out/kaggle.log" 2>/dev/null)" 1

echo '== 3. Status error with no exit-code file -> exit 1, failure error, log kept'
d=$(setup_case noexitfile)
printf 'print("hi")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" STUB_STATUS_MODE=error STUB_OUTPUT_MODE=no_exit_code \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
expect 'missing exit-code file exits 1' "$rc" 1
expect 'terminal kernel failure leaves no live-log processes' \
  "$(live_relay_pids "$d"; live_follower_pids "$d")" ''
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'missing exit-code file record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'failed error 1'
if grep -q 'simulated remote crash' "$d/out/kaggle.log" && grep -q 'simulated remote crash' "$d/err"; then
  ok 'missing exit-code file keeps kaggle.log and prints log tail to stderr'
else
  bad 'missing exit-code file keeps kaggle.log and prints log tail to stderr'
fi

echo '== 3b. Kaggle cancels the kernel (seen live with Blender) -> failure cancelled + hint, partial log kept'
d=$(setup_case cancelled)
printf 'print("hi")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" STUB_STATUS_MODE=cancelled STUB_OUTPUT_MODE=no_exit_code \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
expect 'cancelled kernel exits 1' "$?" 1
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'cancelled kernel record status/failure' "$(jq -r '"\(.status) \(.failure)"' "$rec")" 'failed cancelled'
if grep -q 'CANCELLED' "$d/err" && grep -q 'colab-gpu.sh' "$d/err" && [ -f "$d/out/kaggle.log" ]; then
  ok 'cancelled kernel prints the hint and keeps the partial log'
else
  bad 'cancelled kernel prints the hint and keeps the partial log'
fi

echo '== 4. Status never completes with KAGGLE_WAIT_TIMEOUT=2 -> failure timeout, kernel deleted, <20s'
d=$(setup_case timeout)
printf 'print("never completes")\n' > "$d/src/job.py"
t0=$(date +%s)
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" STUB_STATUS_MODE=hang KAGGLE_POLL=1 KAGGLE_WAIT_TIMEOUT=2 \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
t1=$(date +%s)
elapsed=$((t1 - t0))
if [ "$rc" -ne 0 ]; then ok "timeout exits nonzero (rc=$rc)"; else bad 'timeout exits nonzero (got 0)'; fi
expect 'failure leaves no live-log processes' "$(live_relay_pids "$d"; live_follower_pids "$d")" ''
expect 'failure ends stderr with last progress' \
  "$(tail -n 1 "$d/err")" 'last progress: render · 2/5 · 40% · ETA 0:09'
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'timeout record status/failure' \
  "$(jq -r '"\(.status) \(.failure)"' "$rec")" 'failed timeout'
kernel_id=$(jq -r '.kernel' "$rec")
if grep -q -- "kernels delete $kernel_id -y" "$d/kaggle.log"; then
  ok "timeout deletes kernel ($kernel_id)"
else
  bad "timeout deletes kernel ($kernel_id)"
fi
if [ "$elapsed" -ge 1 ] && [ "$elapsed" -lt 20 ]; then
  ok "timeout finished promptly (elapsed=${elapsed}s)"
else
  bad "timeout timing unexpected (elapsed=${elapsed}s, expected 1..19s)"
fi

echo '== 5. Quota BLOCKED -> no push at all, failure no_quota'
d=$(setup_case blocked)
printf 'print("blocked")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" STUB_QUOTA_JSON='[{"resource":"GPU","used":"0.00h","remaining":"0.20h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]' \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
if [ "$rc" -ne 0 ]; then ok "quota BLOCKED exits nonzero (rc=$rc)"; else bad 'quota BLOCKED exits nonzero (got 0)'; fi
if ! grep -q 'kernels push' "$d/kaggle.log"; then
  ok 'quota BLOCKED performs zero kernels push calls'
else
  bad 'quota BLOCKED performed a push'
fi
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'quota BLOCKED record status/failure' \
  "$(jq -r '"\(.status) \(.failure)"' "$rec")" 'failed no_quota'

echo '== 5b. Quota UNKNOWN warns and continues with quota: "unknown"'
d=$(setup_case unknown_quota)
printf 'print("ok despite unknown quota")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" STUB_QUOTA_JSON='{bad-json' \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
expect 'unknown quota continues and exits 0' "$rc" 0
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'unknown quota records quota: unknown' "$(jq -r '.quota' "$rec")" 'unknown'
if grep -qi 'warning' "$d/err"; then
  ok 'unknown quota prints a warning to stderr'
else
  bad 'unknown quota prints a warning to stderr'
fi

echo '== 5c. Unauthenticated config view fails with error before any push'
d=$(setup_case authfail)
printf 'print("no auth")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" STUB_CONFIG_FAIL=yes \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
rc=$?
expect 'unauthenticated config view exits 1' "$rc" 1
if ! grep -q 'kernels push' "$d/kaggle.log" && grep -q 'Authentication required' "$d/err"; then
  ok 'unauthenticated config view fails before push and reports clear error'
else
  bad 'unauthenticated config view fails before push and reports clear error'
fi
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'unauthenticated record status/failure' "$(jq -r '"\(.status) \(.failure)"' "$rec")" 'failed error'

echo '== 6. SIGTERM while polling -> only this kernel deleted, record killed, exit 130'
d=$(setup_case sigterm)
printf 'print("hi")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" STUB_STATUS_MODE=hang KAGGLE_POLL=1 KAGGLE_WAIT_TIMEOUT=30 \
  READY_MARKER="$d/ready" \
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
expect 'runner reaches polling before SIGTERM' "$ready" yes
expect 'running record contains the absolute live log path' \
  "$(jq -r '"\(.status) \(.live_log)"' "$d/runs"/*.json)" "running $d/out/live.log"
expect_live_log_running "$d/out/live.log.test-pids" "$d/out/live.log"
expect_live_log_running "$d/vm/log-follower.test-pids" "$STUB_KAGGLE kernels logs -f "
kill -TERM "$runner_pid"
wait "$runner_pid"
rc=$?
expect 'SIGTERM leaves no live-log processes' "$(live_relay_pids "$d"; live_follower_pids "$d")" ''
expect 'SIGTERM exits 130' "$rc" 130
rec=$(ls "$d/runs"/*.json | head -n 1)
expect 'SIGTERM record status/failure/exit_code' \
  "$(jq -r '"\(.status) \(.failure) \(.exit_code)"' "$rec")" 'killed killed 130'
kernel_id=$(jq -r '.kernel' "$rec")
del_lines=$(grep 'kernels delete ' "$d/kaggle.log" || true)
if [ -n "$del_lines" ] && ! printf '%s\n' "$del_lines" | grep -qv -- "kernels delete $kernel_id -y$"; then
  ok "SIGTERM deletes only this kernel ($kernel_id)"
else
  bad "SIGTERM delete check failed (kernel='$kernel_id', deletes='$del_lines')"
fi

echo '== 7. Flags & validation (--cpu, --no-internet, --dataset, --tpu, --gpu P100, >20MB --in)'
d=$(setup_case cpu_ds)
printf 'import os; print("DATASETS=" + os.environ["JOB_DATASETS"])\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  STUB_VM="$d/vm" \
  "$RUN" --cpu --no-internet --dataset alice/ds-one --dataset bob/ds-two --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--cpu + --no-internet + --dataset exits 0' "$?" 0
meta="$d/vm/pushed/kernel-metadata.json"
expect '--cpu sets enable_gpu false' "$(jq -r '.enable_gpu' "$meta")" 'false'
expect '--no-internet sets enable_internet false' "$(jq -r '.enable_internet' "$meta")" 'false'
expect '--dataset populates dataset_sources' "$(jq -c '.dataset_sources' "$meta")" '["alice/ds-one","bob/ds-two"]'
if grep 'kernels push ' "$d/kaggle.log" | grep -q -- '--accelerator'; then
  bad '--cpu omits --accelerator flag'
else
  ok '--cpu omits --accelerator flag'
fi
expect '--cpu records model CPU' "$(jq -r '.model' "$d/runs"/*.json)" 'CPU'
if grep -q 'DATASETS=/kaggle/input/ds-one:/kaggle/input/ds-two' "$d/out/kaggle.log"; then
  ok 'JOB_DATASETS passes colon-separated mount dirs'
else
  bad 'JOB_DATASETS passes colon-separated mount dirs'
fi

d=$(setup_case tpu)
printf 'print("x")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  "$RUN" --tpu x "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--tpu x exits 2' "$?" 2
if [ ! -e "$d/kaggle.log" ] && [ -z "$(ls "$d/runs")" ] && grep -q '1197' "$d/err"; then
  ok '--tpu x makes zero kaggle calls and mentions issue #1197'
else
  bad '--tpu x makes zero kaggle calls and mentions issue #1197'
fi

d=$(setup_case p100)
printf 'print("x")\n' > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  "$RUN" --gpu P100 "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--gpu P100 exits 2' "$?" 2
if [ ! -e "$d/kaggle.log" ] && [ -z "$(ls "$d/runs")" ]; then
  ok '--gpu P100 makes zero kaggle calls'
else
  bad '--gpu P100 makes zero kaggle calls'
fi

d=$(setup_case bigin)
printf 'print("x")\n' > "$d/src/job.py"
# 500 KB of random bytes stays ~500 KB compressed: over the 450 KB default (measured Kaggle 400 at 1.87 MB).
dd if=/dev/urandom of="$d/big.bin" bs=1024 count=500 2>/dev/null
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" \
  "$RUN" --in "$d/big.bin" "$d/src/job.py" >/dev/null 2>"$d/err"
expect '--in over 450 KB exits 2' "$?" 2
if [ ! -e "$d/kaggle.log" ] && [ -z "$(ls "$d/runs")" ] && grep -q -- '--dataset' "$d/err"; then
  ok '--in over 450 KB makes zero kaggle calls and points to --dataset'
else
  bad '--in over 450 KB makes zero kaggle calls and points to --dataset'
fi

d=$(setup_case bigsource)
# A big script with small inputs: caught by the whole-source check, before any push.
{ printf '# padding\n'; head -c 700000 /dev/urandom | base64; printf '\nprint("x")\n'; } > "$d/src/job.py"
KAGGLE_BIN="$STUB_KAGGLE" CODEX_RUNS_DIR="$d/runs" KAGGLE_LOG="$d/kaggle.log" STUB_VM="$d/vm" \
  "$RUN" --out "$d/out" "$d/src/job.py" >/dev/null 2>"$d/err"
expect 'kernel source over the limit exits 2' "$?" 2
if ! grep -q 'kernels push' "$d/kaggle.log" 2>/dev/null && grep -q -- '--dataset' "$d/err"; then
  ok 'kernel source over the limit never pushes and points to --dataset'
else
  bad 'kernel source over the limit never pushes and points to --dataset'
fi

echo '== 8. Every delete call across all cases targeted only cc-job-*'
bad_del=no
for log in "$TEMP"/case-*/kaggle.log; do
  [ -e "$log" ] || continue
  if grep 'kernels delete ' "$log" | grep -qvE 'kernels delete testuser/cc-job-[0-9]{8}-[0-9]{6}-[0-9]+ -y$'; then
    bad_del=yes
    bad "unexpected delete call in $log"
  fi
done
if [ "$bad_del" = no ]; then
  ok 'no test ever deleted any other kernel'
fi

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
