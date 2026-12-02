#!/bin/bash
# Usage: kaggle-gpu.sh [--gpu T4 | --cpu] [--in PATH]... [--dataset OWNER/SLUG]... [--out DIR] [--pip "pkgs"] [--internet | --no-internet] [--timeout SECONDS] <script.py> [script args...]
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=job-live-log.sh
. "$SCRIPT_DIR/job-live-log.sh"

ACCEL_TYPE=
ACCEL_VAL=
ACCEL_SET=no
OUT_ARG=
PIP_ARG=
ENABLE_INTERNET=true
TIMEOUT=1800
IN_PATHS=()
DATASETS=()

usage() {
  printf 'usage: kaggle-gpu.sh [--gpu T4 | --cpu] [--in PATH]... [--dataset OWNER/SLUG]... [--out DIR] [--pip "pkgs"] [--internet | --no-internet] [--timeout SECONDS] <script.py> [script args...]\n' >&2
}

set_accel() {
  local kind=$1 val=$2
  if [ "$ACCEL_SET" = yes ]; then
    printf 'kaggle-gpu: conflicting accelerator flags\n' >&2
    exit 2
  fi
  ACCEL_SET=yes
  ACCEL_TYPE=$kind
  ACCEL_VAL=$val
}

while [ $# -gt 0 ]; do
  case $1 in
    --gpu)
      [ $# -ge 2 ] || { printf 'kaggle-gpu: --gpu requires an argument\n' >&2; usage; exit 2; }
      set_accel gpu "$2"; shift 2 ;;
    --gpu=*)
      set_accel gpu "${1#--gpu=}"; shift ;;
    --tpu)
      [ $# -ge 2 ] || { printf 'kaggle-gpu: TPU via push is reported broken (kaggle-cli issue #1197)\n' >&2; exit 2; }
      printf 'kaggle-gpu: TPU via push is reported broken (kaggle-cli issue #1197)\n' >&2
      exit 2 ;;
    --tpu=*)
      printf 'kaggle-gpu: TPU via push is reported broken (kaggle-cli issue #1197)\n' >&2
      exit 2 ;;
    --cpu)
      set_accel cpu ""; shift ;;
    --in)
      [ $# -ge 2 ] || { printf 'kaggle-gpu: --in requires an argument\n' >&2; usage; exit 2; }
      [ -n "$2" ] || { printf 'kaggle-gpu: --in cannot be empty\n' >&2; exit 2; }
      IN_PATHS+=("$2"); shift 2 ;;
    --in=*)
      val=${1#--in=}
      [ -n "$val" ] || { printf 'kaggle-gpu: --in cannot be empty\n' >&2; exit 2; }
      IN_PATHS+=("$val"); shift ;;
    --dataset)
      [ $# -ge 2 ] || { printf 'kaggle-gpu: --dataset requires an argument\n' >&2; usage; exit 2; }
      [ -n "$2" ] || { printf 'kaggle-gpu: --dataset cannot be empty\n' >&2; exit 2; }
      DATASETS+=("$2"); shift 2 ;;
    --dataset=*)
      val=${1#--dataset=}
      [ -n "$val" ] || { printf 'kaggle-gpu: --dataset cannot be empty\n' >&2; exit 2; }
      DATASETS+=("$val"); shift ;;
    --out)
      [ $# -ge 2 ] || { printf 'kaggle-gpu: --out requires an argument\n' >&2; usage; exit 2; }
      [ -n "$2" ] || { printf 'kaggle-gpu: --out cannot be empty\n' >&2; exit 2; }
      OUT_ARG=$2; shift 2 ;;
    --out=*)
      val=${1#--out=}
      [ -n "$val" ] || { printf 'kaggle-gpu: --out cannot be empty\n' >&2; exit 2; }
      OUT_ARG=$val; shift ;;
    --pip)
      [ $# -ge 2 ] || { printf 'kaggle-gpu: --pip requires an argument\n' >&2; usage; exit 2; }
      PIP_ARG=$2; shift 2 ;;
    --pip=*)
      PIP_ARG=${1#--pip=}; shift ;;
    --internet)
      ENABLE_INTERNET=true; shift ;;
    --no-internet)
      ENABLE_INTERNET=false; shift ;;
    --timeout)
      [ $# -ge 2 ] || { printf 'kaggle-gpu: --timeout requires an argument\n' >&2; usage; exit 2; }
      TIMEOUT=$2; shift 2 ;;
    --timeout=*)
      TIMEOUT=${1#--timeout=}; shift ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift; break ;;
    -*)
      printf 'kaggle-gpu: unknown option %s\n' "$1" >&2; usage; exit 2 ;;
    *)
      break ;;
  esac
done

if [ "$ACCEL_SET" = no ]; then
  ACCEL_TYPE=gpu
  ACCEL_VAL=T4
fi

case $ACCEL_TYPE in
  gpu)
    case $ACCEL_VAL in
      T4)
        ENABLE_GPU=true
        ACCEL_FLAGS=(--accelerator NvidiaTeslaT4)
        MODEL=T4x2
        ;;
      P100|p100)
        printf 'kaggle-gpu: P100 GPU is retired on Kaggle; use --gpu T4 or --cpu\n' >&2
        exit 2 ;;
      *)
        printf 'kaggle-gpu: unsupported --gpu value: %s (use T4)\n' "$ACCEL_VAL" >&2
        exit 2 ;;
    esac
    ;;
  cpu)
    ENABLE_GPU=false
    ACCEL_FLAGS=()
    MODEL=CPU
    ;;
esac

case $TIMEOUT in
  ''|*[!0-9]*)
    printf 'kaggle-gpu: invalid --timeout value: %s\n' "$TIMEOUT" >&2
    exit 2 ;;
esac

if [ $# -lt 1 ]; then
  usage
  exit 2
fi

script_arg=$1
shift
script_args=("$@")

if [ ! -f "$script_arg" ] || [ ! -r "$script_arg" ]; then
  printf 'kaggle-gpu: cannot read script: %s\n' "$script_arg" >&2
  exit 2
fi

if [ ${#IN_PATHS[@]} -gt 0 ]; then
  for p in "${IN_PATHS[@]}"; do
    if [ ! -e "$p" ]; then
      printf 'kaggle-gpu: input path not found: %s\n' "$p" >&2
      exit 2
    fi
  done
fi

if [ ${#DATASETS[@]} -gt 0 ]; then
  for ds in "${DATASETS[@]}"; do
    case $ds in
      */*/*|/*|*/|''|*[[:space:]]*)
        printf 'kaggle-gpu: invalid --dataset value (expected OWNER/SLUG): %s\n' "$ds" >&2
        exit 2 ;;
    esac
  done
fi

work_tmp=$(mktemp -d "${TMPDIR:-/tmp}/kaggle-gpu.XXXXXX") || exit 1
KAGGLE_CHILD_PID=
log_follower_pid=
log_started_at=0
kernel_pushed=no
KAGGLE=
KAGGLE_TOKEN=
KERNEL_ID=

cleanup() {
  if [ -n "$log_follower_pid" ] || [ -n "$LIVE_LOG_PID" ]; then stop_log_follower; fi
  delete_kernel
  rm -rf -- "$work_tmp"
}
trap cleanup EXIT

# Bundle --in paths and enforce the size limit before any Kaggle CLI call or run record.
# Inputs travel base64-embedded in the kernel source. Kaggle documents no limit for that source; measured
# 2026-12-02: 339/361 KB tgz pushed fine, 1.87 MB and 5.06 MB tgz got a bare 400 from SaveKernel.
MAX_IN_BYTES=${KAGGLE_MAX_IN_BYTES:-460800}            # 450 KB compressed --in
MAX_SOURCE_BYTES=${KAGGLE_MAX_SOURCE_BYTES:-655360}    # 640 KB whole entry.py (inputs + script, base64)
has_in=no
if [ ${#IN_PATHS[@]} -gt 0 ]; then
  has_in=yes
  tar_args=()
  for p in "${IN_PATHS[@]}"; do
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do
      p=${p%/}
    done
    p_dir=$(cd "$(dirname "$p")" && pwd) || exit 1
    p_base=${p##*/}
    tar_args+=(-C "$p_dir" "$p_base")
  done
  if ! COPYFILE_DISABLE=1 tar -czf "$work_tmp/in.tgz" "${tar_args[@]}"; then
    printf 'kaggle-gpu: failed to archive --in paths\n' >&2
    exit 1
  fi
  in_bytes=$(wc -c < "$work_tmp/in.tgz" | tr -d '[:space:]')
  if [ "$in_bytes" -gt "$MAX_IN_BYTES" ]; then
    printf 'kaggle-gpu: --in archive (%s bytes) exceeds the %s-byte limit for inputs embedded in the kernel (Kaggle rejects larger sources with a bare 400); upload large inputs as a private Kaggle dataset and pass --dataset OWNER/SLUG\n' "$in_bytes" "$MAX_IN_BYTES" >&2
    exit 2
  fi
fi

resolve_bin() {
  local local_kaggle="$HOME/.local/bin/kaggle"
  if [ -n "${KAGGLE_BIN:-}" ]; then
    KAGGLE=$KAGGLE_BIN
  elif [ -x "$local_kaggle" ]; then
    KAGGLE=$local_kaggle
  else
    KAGGLE=$(command -v kaggle || echo "$local_kaggle")
  fi
  JQ=$(command -v jq) || JQ=/usr/bin/jq
}

kaggle_run() {
  KAGGLE_API_TOKEN="$KAGGLE_TOKEN" "$@" &
  KAGGLE_CHILD_PID=$!
  wait "$KAGGLE_CHILD_PID"
  local rc=$?
  KAGGLE_CHILD_PID=
  return "$rc"
}

kaggle_stop_child() {
  local pid=$1 deadline=$((SECONDS + 5))
  [ -n "$pid" ] || return 0
  kill -TERM "$pid" 2>/dev/null
  while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null
  fi
  wait "$pid" 2>/dev/null
}

start_log_follower() {
  log_started_at=$SECONDS
  LIVE_LOG_STARTING=yes
  if job_live_log_open '^@@KAGGLE_JOB_EXIT@@'; then
    KAGGLE_API_TOKEN="$KAGGLE_TOKEN" "$KAGGLE" kernels logs -f "$KERNEL_ID" >&8 8>&- 2>/dev/null &
    log_follower_pid=$!
  fi
  job_live_log_started
}

stop_log_follower() {
  kaggle_stop_child "$log_follower_pid"
  log_follower_pid=
  job_live_log_wait
}

delete_kernel() {
  if [ "$kernel_pushed" = yes ] && [ -n "${KERNEL_ID:-}" ] && [ -n "${KAGGLE:-}" ]; then
    kernel_pushed=no
    if ! KAGGLE_API_TOKEN="$KAGGLE_TOKEN" "$KAGGLE" kernels delete "$KERNEL_ID" -y >/dev/null 2>&1; then
      printf 'kaggle-gpu: warning: failed to delete kernel %s\n' "$KERNEL_ID" >&2
    fi
  fi
}

resolve_bin
RUNS_DIR=${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}
BATCH=${CODEX_BATCH:-adhoc}

script_dir=$(cd "$(dirname "$script_arg")" && pwd) || exit 1
script_base=${script_arg##*/}
script_path=$script_dir/$script_base
name=${script_base%.py}

if [ -z "$OUT_ARG" ]; then
  out_path=$script_dir/$name.kaggle-out
else
  while [ "${#OUT_ARG}" -gt 1 ] && [ "${OUT_ARG%/}" != "$OUT_ARG" ]; do
    OUT_ARG=${OUT_ARG%/}
  done
  mkdir -p -- "$OUT_ARG" || exit 1
  out_path=$(cd "$OUT_ARG" && pwd) || exit 1
fi
mkdir -p -- "$out_path" || exit 1

live_log="$out_path/live.log"
: > "$live_log" || exit 1

mkdir -p -- "$RUNS_DIR" || exit 1
timestamp=$(date '+%Y%m%d-%H%M%S %s') || exit 1
id=${timestamp% *}-$$
started_at=${timestamp##* }
record=$RUNS_DIR/$id.json
SLUG="cc-job-$id"
# Lowercase slug <= 50 chars
SLUG=$(printf '%s' "$SLUG" | tr '[:upper:]' '[:lower:]')

FAILURE=
QUOTA_STATUS=

write_record() {
  "$JQ" -n \
    --arg id "$id" --arg name "$name" --arg batch "$BATCH" \
    --arg brief "$script_path" --arg workdir "$script_dir" \
    --arg engine "kaggle" --arg model "$MODEL" \
    --argjson pid "$$" \
    --arg status "$1" --argjson exit_code "$2" \
    --argjson started_at "$started_at" --argjson ended_at "$3" \
    --arg failure "${FAILURE:-}" \
    --arg out "$out_path" --arg live_log "$live_log" \
    --arg kernel "${KERNEL_ID:-}" \
    --arg quota "${QUOTA_STATUS:-}" \
    '{
      $id, $name, $batch, $brief, $workdir, $engine, $model, $pid,
      $status, $exit_code, $started_at, $ended_at,
      failure: (if $failure == "" then null else $failure end),
      $out, $live_log,
      kernel: (if $kernel == "" then null else $kernel end),
      quota: (if $quota == "" then null else $quota end)
    }' > "$record.tmp" && mv -f -- "$record.tmp" "$record"
}

write_final_record() {
  local ended_at
  if ! ended_at=$(date +%s) || ! write_record "$1" "$2" "$ended_at"; then
    printf 'kaggle-gpu: failed to write final record %s (status %s)\n' "$record" "$1" >&2
    exit 1
  fi
  case $1 in failed|killed) job_print_last_progress ;; esac
}

prune_records() (
  LC_ALL=C
  shopt -s nullglob
  records=("$RUNS_DIR"/*.json)
  excess=$((${#records[@]} - 50))
  for ((i=0; i<excess; i++)); do
    candidate=${records[i]}
    pid=$("$JQ" -r 'select(.status == "running") | .pid |
      select(type == "number" and . > 0 and . <= 2147483647 and . == floor)' \
      "$candidate" 2>/dev/null) || continue
    if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
      continue
    fi
    rm -f -- "$candidate"
  done
)

on_signal() {
  if [ "$LIVE_LOG_STARTING" = yes ]; then
    LIVE_LOG_INTERRUPTED=yes
    return
  fi
  trap '' INT TERM HUP
  kaggle_stop_child "$KAGGLE_CHILD_PID"
  KAGGLE_CHILD_PID=
  stop_log_follower
  delete_kernel
  rm -rf -- "$work_tmp"
  FAILURE=killed
  write_final_record killed 130
  prune_records
  exit 130
}

trap on_signal INT TERM HUP

write_record running null null
prune_records

# Read API token without ever exporting it globally or writing it to disk.
token_from_env=no
if [ -n "${KAGGLE_TOKEN_CMD:-}" ]; then
  KAGGLE_TOKEN=$(sh -c "$KAGGLE_TOKEN_CMD" 2>/dev/null | tr -d '\r\n')
elif [ -n "${KAGGLE_API_TOKEN:-}" ]; then
  KAGGLE_TOKEN=$KAGGLE_API_TOKEN
  token_from_env=yes
else
  KAGGLE_TOKEN=$(security find-generic-password -a "${USER:-$(id -un)}" -s kaggle-api-token -w 2>/dev/null | tr -d '\r\n')
fi
unset KAGGLE_API_TOKEN

if [ -z "$KAGGLE_TOKEN" ]; then
  printf 'kaggle-gpu: Authentication required to call the Kaggle API (missing token).\n' >&2
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
fi

# Resolve Kaggle username before any push.
if [ -n "${KAGGLE_USERNAME:-}" ]; then
  OWNER=$KAGGLE_USERNAME
else
  kaggle_run "$KAGGLE" config view >"$work_tmp/config.log" 2>&1
  cfg_rc=$?
  if [ "$cfg_rc" -ne 0 ] || grep -qi 'authentication required' "$work_tmp/config.log"; then
    cat "$work_tmp/config.log" >&2
    FAILURE=error
    write_final_record failed 1
    prune_records
    exit 1
  fi
  OWNER=$(awk '/^[[:space:]]*-[[:space:]]*username:[[:space:]]*/ {
    sub(/^[[:space:]]*-[[:space:]]*username:[[:space:]]*/, "");
    gsub(/[[:space:]]+$/, "");
    print;
    exit
  }' "$work_tmp/config.log")
  if [ -z "$OWNER" ] || [ "$OWNER" = "None" ] || [ "$OWNER" = "null" ]; then
    printf 'kaggle-gpu: could not determine Kaggle username from config view\n' >&2
    cat "$work_tmp/config.log" >&2
    FAILURE=error
    write_final_record failed 1
    prune_records
    exit 1
  fi
fi

KERNEL_ID="$OWNER/$SLUG"
write_record running null null

# Check weekly quota before pushing.
if [ "$token_from_env" = yes ]; then
  usage_out=$(KAGGLE_API_TOKEN="$KAGGLE_TOKEN" "$SCRIPT_DIR/kaggle-usage.sh" 2>&1)
else
  usage_out=$("$SCRIPT_DIR/kaggle-usage.sh" 2>&1)
fi
usage_line=$(printf '%s\n' "$usage_out" | tail -n 1)
case $usage_line in
  STATUS=BLOCKED*)
    QUOTA_STATUS=blocked
    printf '%s\n' "$usage_out" >&2
    FAILURE=no_quota
    write_final_record failed 1
    prune_records
    exit 1 ;;
  STATUS=THROTTLE*)
    QUOTA_STATUS=throttle ;;
  STATUS=OK*)
    QUOTA_STATUS=ok ;;
  *)
    QUOTA_STATUS=unknown
    printf 'kaggle-gpu: warning: Kaggle quota unavailable (%s); continuing\n' "$usage_line" >&2 ;;
esac
write_record running null null

# Build kernel folder (metadata + entry script). Never write KAGGLE_TOKEN anywhere here.
kernel_dir="$work_tmp/kernel"
mkdir -p "$kernel_dir" || exit 1

if [ ${#DATASETS[@]} -eq 0 ]; then
  datasets_json='[]'
  dataset_slugs_json='[]'
else
  datasets_json=$("$JQ" -cn '$ARGS.positional' --args -- "${DATASETS[@]}") || exit 1
  ds_slugs=()
  for ds in "${DATASETS[@]}"; do
    ds_slugs+=("${ds#*/}")
  done
  dataset_slugs_json=$("$JQ" -cn '$ARGS.positional' --args -- "${ds_slugs[@]}") || exit 1
fi

"$JQ" -n \
  --arg id "$KERNEL_ID" \
  --arg title "$SLUG" \
  --arg code_file "entry.py" \
  --argjson enable_gpu "$ENABLE_GPU" \
  --argjson enable_internet "$ENABLE_INTERNET" \
  --argjson dataset_sources "$datasets_json" \
  '{
    id: $id,
    title: $title,
    code_file: $code_file,
    language: "python",
    kernel_type: "script",
    is_private: true,
    enable_gpu: $enable_gpu,
    enable_internet: $enable_internet,
    dataset_sources: $dataset_sources
  }' > "$kernel_dir/kernel-metadata.json" || exit 1

if ! "$JQ" -e '.is_private == true' "$kernel_dir/kernel-metadata.json" >/dev/null 2>&1; then
  printf 'kaggle-gpu: refusing to push non-private kernel\n' >&2
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
fi

script_name_json=$("$JQ" -Rn --arg s "$script_base" '$s') || exit 1
if [ ${#script_args[@]} -eq 0 ]; then
  args_json='[]'
else
  args_json=$("$JQ" -cn '$ARGS.positional' --args -- "${script_args[@]}") || exit 1
fi
pip_json=$("$JQ" -Rn --arg p "$PIP_ARG" '$p') || exit 1

entry_py="$kernel_dir/entry.py"
cat > "$entry_py" <<EOF
import base64
import io
import os
import shlex
import subprocess
import sys
import tarfile
import traceback

JOB_ROOT = os.environ.get("JOB_ROOT", "/kaggle/tmp/job")
JOB_WORK = os.environ.get("JOB_WORK", "/kaggle/working")
KAGGLE_INPUT_ROOT = os.environ.get("KAGGLE_INPUT_ROOT", "/kaggle/input")
SCRIPT_NAME = $script_name_json
SCRIPT_ARGS = $args_json
PIP_SPEC = $pip_json
DATASET_SLUGS = $dataset_slugs_json
EOF

printf 'SCRIPT_B64 = """\n' >> "$entry_py"
base64 < "$script_path" >> "$entry_py" || exit 1
printf '\n"""\n' >> "$entry_py"

printf 'IN_TGZ_B64 = """\n' >> "$entry_py"
if [ "$has_in" = yes ]; then
  base64 < "$work_tmp/in.tgz" >> "$entry_py" || exit 1
fi
printf '\n"""\n' >> "$entry_py"

cat >> "$entry_py" <<'EOF'


def run_streamed(cmd, cwd=None, env=None):
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        bufsize=1,
    )
    assert proc.stdout is not None
    for line in proc.stdout:
        print(line, end="", flush=True)
    return proc.wait()


def write_exit_code(exit_code_file, rc):
    with open(exit_code_file, "w") as fh:
        fh.write(f"{rc}\n")
    print(f"@@KAGGLE_JOB_EXIT@@ {rc}", flush=True)


def main():
    in_dir = os.path.join(JOB_ROOT, "in")
    out_dir = os.path.join(JOB_WORK, "out")
    exit_code_file = os.path.join(JOB_WORK, "__job_exit_code")
    script_file = os.path.join(JOB_ROOT, SCRIPT_NAME)

    os.makedirs(JOB_ROOT, exist_ok=True)
    os.makedirs(JOB_WORK, exist_ok=True)
    os.makedirs(in_dir, exist_ok=True)
    os.makedirs(out_dir, exist_ok=True)

    try:
        in_b64 = IN_TGZ_B64.strip()
        if in_b64:
            tar_bytes = base64.b64decode(in_b64)
            extract_kwargs = {"filter": "data"} if hasattr(tarfile, "data_filter") else {}
            with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:gz") as tf:
                tf.extractall(in_dir, **extract_kwargs)

        pip_pkgs = shlex.split(PIP_SPEC) if PIP_SPEC.strip() else []
        if pip_pkgs:
            print(f"[setup] pip install {' '.join(pip_pkgs)}", flush=True)
            rc = run_streamed([sys.executable, "-m", "pip", "install", "-q", *pip_pkgs], cwd=JOB_ROOT)
            if rc != 0:
                print(f"[setup] pip install failed (rc={rc})", file=sys.stderr, flush=True)
                write_exit_code(exit_code_file, rc)
                return

        with open(script_file, "wb") as fh:
            fh.write(base64.b64decode(SCRIPT_B64.strip()))

        env = os.environ.copy()
        env["JOB_IN"] = in_dir
        env["JOB_OUT"] = out_dir
        env["JOB_DATASETS"] = ":".join(os.path.join(KAGGLE_INPUT_ROOT, s) for s in DATASET_SLUGS)
        rc = run_streamed([sys.executable, "-u", script_file, *SCRIPT_ARGS], cwd=JOB_ROOT, env=env)
        write_exit_code(exit_code_file, rc)
    except Exception:
        traceback.print_exc()
        write_exit_code(exit_code_file, 1)


if __name__ == "__main__":
    main()
EOF

# The whole kernel source (inputs + script, base64) must stay small: checked before any push.
source_bytes=$(wc -c < "$entry_py" | tr -d '[:space:]')
if [ "$source_bytes" -gt "$MAX_SOURCE_BYTES" ]; then
  printf 'kaggle-gpu: kernel source is %s bytes, over the %s-byte limit (Kaggle rejects large sources with a bare 400); move inputs or big code into a private Kaggle dataset and pass --dataset OWNER/SLUG\n' "$source_bytes" "$MAX_SOURCE_BYTES" >&2
  FAILURE=error
  write_final_record failed 2
  prune_records
  exit 2
fi

# Push the private kernel.
kaggle_run "$KAGGLE" kernels push -p "$kernel_dir" -t "$TIMEOUT" ${ACCEL_FLAGS[@]+"${ACCEL_FLAGS[@]}"} >"$work_tmp/push.log" 2>&1
push_rc=$?
if [ "$push_rc" -ne 0 ]; then
  cat "$work_tmp/push.log" >&2
  if grep -q '400 Client Error' "$work_tmp/push.log"; then
    printf 'kaggle-gpu: Kaggle refused the kernel (400). A frequent cause is a kernel source that is too large (this one: %s bytes); use --dataset for big inputs.\n' "$source_bytes" >&2
  fi
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
fi
kernel_pushed=yes
start_log_follower

# Poll status until terminal state or overall wall limit.
poll_interval=${KAGGLE_POLL:-30}
case $poll_interval in ''|*[!0-9]*) poll_interval=30 ;; esac
wait_timeout=${KAGGLE_WAIT_TIMEOUT:-$((TIMEOUT + 1800))}
case $wait_timeout in ''|*[!0-9]*) wait_timeout=$((TIMEOUT + 1800)) ;; esac

deadline=$((SECONDS + wait_timeout))
kernel_status=
status_errors=0
last_status_class=
queued_since_sec=
queued_since_hhmm=
kernel_lower=$(printf '%s' "$KERNEL_ID" | tr '[:upper:]' '[:lower:]')

while :; do
  kaggle_run "$KAGGLE" kernels status "$KERNEL_ID" >"$work_tmp/status.log" 2>&1
  status_rc=$?
  if [ "$status_rc" -eq 0 ]; then
    status_errors=0
    cleaned=$(tr '[:upper:]' '[:lower:]' < "$work_tmp/status.log")
    cleaned=${cleaned//"$kernel_lower"/}
    if printf '%s\n' "$cleaned" | grep -qE '(^|[^a-z])(complete|completed|succeeded)([^a-z]|$)'; then
      kernel_status=complete
      break
    elif printf '%s\n' "$cleaned" | grep -qE '(^|[^a-z])(error|failed)([^a-z]|$)'; then
      kernel_status=error
      break
    elif printf '%s\n' "$cleaned" | grep -qE '(^|[^a-z])(cancel|canceled|cancelled|cancel_acknowledged|cancelacknowledged|cancel_requested|cancelrequested)([^a-z]|$)'; then
      kernel_status=cancelled
      break
    fi
    status_class=
    if printf '%s\n' "$cleaned" | grep -qE '(^|[^a-z])(queued|pending)([^a-z]|$)'; then
      status_class=queued
    elif printf '%s\n' "$cleaned" | grep -qE '(^|[^a-z])running([^a-z]|$)'; then
      status_class=running
    fi
    if [ -n "$status_class" ] && [ "$status_class" != "$last_status_class" ]; then
      if [ "$status_class" = queued ]; then
        if [ -z "$queued_since_sec" ]; then
          queued_since_sec=$SECONDS
          queued_since_hhmm=$(date +%H:%M)
        fi
        if [ -n "${live_log:-}" ]; then
          printf 'kaggle: queued, waiting for a GPU (since %s)\n' "$queued_since_hhmm" >> "$live_log" 2>/dev/null || true
        fi
      elif [ "$status_class" = running ]; then
        if [ -n "${live_log:-}" ]; then
          if [ -n "$queued_since_sec" ]; then
            queued_mins=$(( (SECONDS - queued_since_sec) / 60 ))
            [ "$queued_mins" -lt 1 ] && queued_mins=1
            printf 'kaggle: running on %s (queued %sm)\n' "$MODEL" "$queued_mins" >> "$live_log" 2>/dev/null || true
          else
            printf 'kaggle: running on %s\n' "$MODEL" >> "$live_log" 2>/dev/null || true
          fi
        fi
      fi
      last_status_class=$status_class
    fi
  else
    if grep -qiE 'authentication required|sign in|unauthorized' "$work_tmp/status.log"; then
      cat "$work_tmp/status.log" >&2
      stop_log_follower
      delete_kernel
      FAILURE=error
      write_final_record failed 1
      prune_records
      exit 1
    fi
    status_errors=$((status_errors + 1))
  fi

  if [ "$SECONDS" -ge "$deadline" ]; then
    printf 'kaggle-gpu: timed out after %ss waiting for kernel %s\n' "$wait_timeout" "$KERNEL_ID" >&2
    stop_log_follower
    delete_kernel
    FAILURE=timeout
    write_final_record failed 124
    prune_records
    exit 124
  fi

  if [ "$((SECONDS - log_started_at))" -ge 30 ] &&
     { [ -z "$log_follower_pid" ] || ! kill -0 "$log_follower_pid" 2>/dev/null; }; then
    stop_log_follower
    start_log_follower
  fi

  rem=$((deadline - SECONDS))
  sleep_for=$poll_interval
  [ "$rem" -lt "$sleep_for" ] && sleep_for=$rem
  if [ "$sleep_for" -gt 0 ]; then
    sleep "$sleep_for" &
    KAGGLE_CHILD_PID=$!
    wait "$KAGGLE_CHILD_PID"
    KAGGLE_CHILD_PID=
  fi
done
stop_log_follower

# Download outputs and logs into temp dir, then deliver to --out.
dl_dir="$work_tmp/dl"
mkdir -p -- "$dl_dir" || exit 1
kaggle_run "$KAGGLE" kernels output "$KERNEL_ID" -p "$dl_dir" -o -q >"$work_tmp/output.log" 2>&1
dl_rc=$?

# Locate downloaded log or fall back to `kaggle kernels logs`.
log_src=""
if [ -f "$dl_dir/$SLUG.log" ]; then
  log_src="$dl_dir/$SLUG.log"
else
  for f in "$dl_dir"/*.log; do
    [ -f "$f" ] || continue
    log_src=$f
    break
  done
fi

if [ -n "$log_src" ]; then
  cp -f -- "$log_src" "$out_path/kaggle.log" 2>/dev/null || :
else
  kaggle_run "$KAGGLE" kernels logs "$KERNEL_ID" >"$work_tmp/kernels_logs.log" 2>&1 || true
  if [ -s "$work_tmp/kernels_logs.log" ]; then
    cp -f -- "$work_tmp/kernels_logs.log" "$out_path/kaggle.log" 2>/dev/null || :
  elif [ -s "$work_tmp/output.log" ]; then
    cp -f -- "$work_tmp/output.log" "$out_path/kaggle.log" 2>/dev/null || :
  fi
fi

if [ -d "$dl_dir/out" ]; then
  (
    shopt -s dotglob nullglob
    items=("$dl_dir/out"/*)
    if [ ${#items[@]} -gt 0 ]; then
      cp -R -- "${items[@]}" "$out_path/" && rm -rf -- "$dl_dir/out"
    fi
  ) || dl_rc=1
fi

script_rc=""
if [ -f "$dl_dir/__job_exit_code" ]; then
  script_rc=$(tr -d '[:space:]' < "$dl_dir/__job_exit_code")
fi

delete_kernel

valid_rc=no
case $script_rc in
  ''|'-') valid_rc=no ;;
  -*)
    case ${script_rc#-} in ''|*[!0-9]*) valid_rc=no ;; *) valid_rc=yes ;; esac ;;
  *[!0-9]*) valid_rc=no ;;
  *) valid_rc=yes ;;
esac

if [ "$valid_rc" != yes ]; then
  printf 'kaggle-gpu: missing __job_exit_code (status=%s, output rc=%s); last log lines:\n' \
    "$kernel_status" "$dl_rc" >&2
  [ -f "$out_path/kaggle.log" ] && tail -15 "$out_path/kaggle.log" >&2
  FAILURE=error
  if [ "$kernel_status" = cancelled ]; then
    FAILURE=cancelled
    printf '%s\n' 'kaggle-gpu: Kaggle CANCELLED the kernel. Seen live: Kaggle cancels downloaded GPU binaries (e.g. the standalone Blender program) under full load within seconds, likely abuse detection. Stop: do not retry or work around it; record it, tell the owner, and run this kind of job with colab-gpu.sh instead.' >&2
  fi
  write_final_record failed 1
  prune_records
  exit 1
fi

if [ "$kernel_status" = error ] || [ "$kernel_status" = cancelled ]; then
  final_rc=$script_rc
  [ "$final_rc" -eq 0 ] && final_rc=1
  FAILURE=error
  if [ "$kernel_status" = cancelled ]; then
    FAILURE=cancelled
    printf '%s\n' 'kaggle-gpu: Kaggle CANCELLED the kernel. Seen live: Kaggle cancels downloaded GPU binaries (e.g. the standalone Blender program) under full load within seconds, likely abuse detection. Stop: do not retry or work around it; record it, tell the owner, and run this kind of job with colab-gpu.sh instead.' >&2
  fi
  write_final_record failed "$final_rc"
  prune_records
  exit "$final_rc"
fi

if [ "$script_rc" -eq 0 ]; then
  FAILURE=
  write_final_record done 0
  prune_records
  exit 0
fi

FAILURE=error
write_final_record failed "$script_rc"
prune_records
exit "$script_rc"
