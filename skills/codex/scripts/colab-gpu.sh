#!/bin/bash
# Usage: colab-gpu.sh [--gpu T4|L4|A100|H100|G4 | --tpu V5E1|V6E1 | --cpu] [--in PATH]... [--out DIR] [--pip "pkg1 pkg2"] [--timeout SECONDS] <script.py> [script args...]
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=colab-common.sh
. "$SCRIPT_DIR/colab-common.sh"
# shellcheck source=job-live-log.sh
. "$SCRIPT_DIR/job-live-log.sh"

ACCEL_TYPE=
ACCEL_VAL=
ACCEL_SET=no
OUT_ARG=
PIP_ARG=
TIMEOUT=1800
IN_PATHS=()

usage() {
  printf 'usage: colab-gpu.sh [--gpu T4|L4|A100|H100|G4 | --tpu V5E1|V6E1 | --cpu] [--in PATH]... [--out DIR] [--pip "pkg1 pkg2"] [--timeout SECONDS] <script.py> [script args...]\n' >&2
}

set_accel() {
  local kind=$1 val=$2
  if [ "$ACCEL_SET" = yes ]; then
    printf 'colab-gpu: conflicting accelerator flags\n' >&2
    exit 2
  fi
  ACCEL_SET=yes
  ACCEL_TYPE=$kind
  ACCEL_VAL=$val
}

while [ $# -gt 0 ]; do
  case $1 in
    --gpu)
      [ $# -ge 2 ] || { printf 'colab-gpu: --gpu requires an argument\n' >&2; usage; exit 2; }
      set_accel gpu "$2"; shift 2 ;;
    --gpu=*)
      set_accel gpu "${1#--gpu=}"; shift ;;
    --tpu)
      [ $# -ge 2 ] || { printf 'colab-gpu: --tpu requires an argument\n' >&2; usage; exit 2; }
      set_accel tpu "$2"; shift 2 ;;
    --tpu=*)
      set_accel tpu "${1#--tpu=}"; shift ;;
    --cpu)
      set_accel cpu ""; shift ;;
    --in)
      [ $# -ge 2 ] || { printf 'colab-gpu: --in requires an argument\n' >&2; usage; exit 2; }
      [ -n "$2" ] || { printf 'colab-gpu: --in cannot be empty\n' >&2; exit 2; }
      IN_PATHS+=("$2"); shift 2 ;;
    --in=*)
      val=${1#--in=}
      [ -n "$val" ] || { printf 'colab-gpu: --in cannot be empty\n' >&2; exit 2; }
      IN_PATHS+=("$val"); shift ;;
    --out)
      [ $# -ge 2 ] || { printf 'colab-gpu: --out requires an argument\n' >&2; usage; exit 2; }
      [ -n "$2" ] || { printf 'colab-gpu: --out cannot be empty\n' >&2; exit 2; }
      OUT_ARG=$2; shift 2 ;;
    --out=*)
      val=${1#--out=}
      [ -n "$val" ] || { printf 'colab-gpu: --out cannot be empty\n' >&2; exit 2; }
      OUT_ARG=$val; shift ;;
    --pip)
      [ $# -ge 2 ] || { printf 'colab-gpu: --pip requires an argument\n' >&2; usage; exit 2; }
      PIP_ARG=$2; shift 2 ;;
    --pip=*)
      PIP_ARG=${1#--pip=}; shift ;;
    --timeout)
      [ $# -ge 2 ] || { printf 'colab-gpu: --timeout requires an argument\n' >&2; usage; exit 2; }
      TIMEOUT=$2; shift 2 ;;
    --timeout=*)
      TIMEOUT=${1#--timeout=}; shift ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift; break ;;
    -*)
      printf 'colab-gpu: unknown option %s\n' "$1" >&2; usage; exit 2 ;;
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
      T4|L4|A100|H100|G4) ;;
      *) printf 'colab-gpu: unknown --gpu value: %s\n' "$ACCEL_VAL" >&2; exit 2 ;;
    esac
    ACCEL_FLAGS=(--gpu "$ACCEL_VAL")
    MODEL=$ACCEL_VAL
    ;;
  tpu)
    case $ACCEL_VAL in
      V5E1|V6E1) ;;
      *) printf 'colab-gpu: unknown --tpu value: %s\n' "$ACCEL_VAL" >&2; exit 2 ;;
    esac
    ACCEL_FLAGS=(--tpu "$ACCEL_VAL")
    MODEL=$ACCEL_VAL
    ;;
  cpu)
    ACCEL_FLAGS=()
    MODEL=CPU
    ;;
esac

case $TIMEOUT in
  ''|*[!0-9]*)
    printf 'colab-gpu: invalid --timeout value: %s\n' "$TIMEOUT" >&2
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
  printf 'colab-gpu: cannot read script: %s\n' "$script_arg" >&2
  exit 2
fi

if [ ${#IN_PATHS[@]} -gt 0 ]; then
  for p in "${IN_PATHS[@]}"; do
    if [ ! -e "$p" ]; then
      printf 'colab-gpu: input path not found: %s\n' "$p" >&2
      exit 2
    fi
  done
fi

colab_resolve_bin
RUNS_DIR=${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}
BATCH=${CODEX_BATCH:-adhoc}

script_dir=$(cd "$(dirname "$script_arg")" && pwd) || exit 1
script_base=${script_arg##*/}
script_path=$script_dir/$script_base
name=${script_base%.py}

if [ -z "$OUT_ARG" ]; then
  out_path=$script_dir/$name.colab-out
else
  while [ "${#OUT_ARG}" -gt 1 ] && [ "${OUT_ARG%/}" != "$OUT_ARG" ]; do
    OUT_ARG=${OUT_ARG%/}
  done
  mkdir -p -- "$OUT_ARG" || exit 1
  out_path=$(cd "$OUT_ARG" && pwd) || exit 1
fi
mkdir -p -- "$out_path" || exit 1

live_log="$out_path/live.log"
: >> "$live_log" || exit 1

mkdir -p -- "$RUNS_DIR" || exit 1
timestamp=$(date '+%Y%m%d-%H%M%S %s') || exit 1
id=${timestamp% *}-$$
started_at=${timestamp##* }
record=$RUNS_DIR/$id.json
SESSION="colab-gpu-$$"

FAILURE=

write_record() {
  "$JQ" -n \
    --arg id "$id" --arg name "$name" --arg batch "$BATCH" \
    --arg brief "$script_path" --arg workdir "$script_dir" \
    --arg engine "colab" --arg model "$MODEL" \
    --argjson pid "$$" \
    --arg status "$1" --argjson exit_code "$2" \
    --argjson started_at "$started_at" --argjson ended_at "$3" \
    --arg failure "${FAILURE:-}" \
    --arg out "$out_path" --arg live_log "$live_log" \
    '{
      $id, $name, $batch, $brief, $workdir, $engine, $model, $pid,
      $status, $exit_code, $started_at, $ended_at,
      failure: (if $failure == "" then null else $failure end),
      $out, $live_log
    }' > "$record.tmp" && usage_replace "$record.tmp" "$record"
}

write_final_record() {
  local ended_at
  if ! ended_at=$(date +%s) || ! write_record "$1" "$2" "$ended_at"; then
    printf 'colab-gpu: failed to write final record %s (status %s)\n' "$record" "$1" >&2
    exit 1
  fi
  case $1 in failed|killed) job_print_last_progress ;; esac
}

prune_records() {
  colab_prune_records "$RUNS_DIR"
}

work_tmp=$(mktemp -d "${TMPDIR:-/tmp}/colab-gpu.XXXXXX") || exit 1
session_created=no
allocating=no

stop_session() {
  if [ "$session_created" = yes ] || [ "$allocating" = yes ]; then
    colab_stop_own "$SESSION" "colab-gpu" || true
    session_created=no
    allocating=no
  fi
}

cleanup() {
  colab_kill_children
  job_live_log_wait
  stop_session
  rm -rf -- "$work_tmp"
}

on_signal() {
  if [ "$COLAB_STARTING" = yes ]; then
    COLAB_INTERRUPTED=yes
    return
  fi
  if [ "$LIVE_LOG_STARTING" = yes ]; then
    LIVE_LOG_INTERRUPTED=yes
    return
  fi
  trap '' INT TERM HUP
  colab_kill_children
  job_live_log_wait
  stop_session
  rm -rf -- "$work_tmp"
  FAILURE=killed
  write_final_record killed 130
  prune_records
  exit 130
}

trap cleanup EXIT
trap on_signal INT TERM HUP

write_record running null null
prune_records

# Bundle --in paths into one archive while preserving each item's basename.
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
    printf 'colab-gpu: failed to archive --in paths\n' >&2
    FAILURE=error
    write_final_record failed 1
    prune_records
    exit 1
  fi
fi

# Generate the remote Python driver.
script_name_json=$(MSYS2_ARG_CONV_EXCL='*' "$JQ" -Rn --arg s "$script_base" '$s') || exit 1
if [ ${#script_args[@]} -eq 0 ]; then
  args_json='[]'
else
  args_json=$(MSYS2_ARG_CONV_EXCL='*' "$JQ" -cn '$ARGS.positional' --args -- "${script_args[@]}") || exit 1
fi
pip_json=$(MSYS2_ARG_CONV_EXCL='*' "$JQ" -Rn --arg p "$PIP_ARG" '$p') || exit 1

driver_py="$work_tmp/driver.py"
cat > "$driver_py" <<EOF
import os
import shlex
import subprocess
import sys
import tarfile

JOB_ROOT = os.environ.get("JOB_ROOT", "/content/job")
SCRIPT_NAME = $script_name_json
SCRIPT_ARGS = $args_json
PIP_SPEC = $pip_json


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


def pack_out(out_dir, out_tgz):
    with tarfile.open(out_tgz, "w:gz") as tf:
        for entry in sorted(os.listdir(out_dir)):
            tf.add(os.path.join(out_dir, entry), arcname=entry)
    print(f"@@COLAB_GPU_OUT@@ {os.path.getsize(out_tgz)}", flush=True)


def main():
    in_dir = os.path.join(JOB_ROOT, "in")
    out_dir = os.path.join(JOB_ROOT, "out")
    in_tgz = os.path.join(JOB_ROOT, "in.tgz")
    out_tgz = os.path.join(JOB_ROOT, "out.tgz")
    script_path = os.path.join(JOB_ROOT, SCRIPT_NAME)

    os.makedirs(in_dir, exist_ok=True)
    os.makedirs(out_dir, exist_ok=True)

    if os.path.exists(in_tgz):
        extract_kwargs = {"filter": "data"} if hasattr(tarfile, "data_filter") else {}
        with tarfile.open(in_tgz, "r:gz") as tf:
            tf.extractall(in_dir, **extract_kwargs)

    pip_pkgs = shlex.split(PIP_SPEC) if PIP_SPEC.strip() else []
    if pip_pkgs:
        print(f"[setup] pip install {' '.join(pip_pkgs)}", flush=True)
        rc = run_streamed([sys.executable, "-m", "pip", "install", "-q", *pip_pkgs], cwd=JOB_ROOT)
        if rc != 0:
            print(f"[setup] pip install failed (rc={rc})", file=sys.stderr, flush=True)
            print(f"@@COLAB_GPU_EXIT@@ {rc}", flush=True)
            pack_out(out_dir, out_tgz)
            return

    env = os.environ.copy()
    env["JOB_IN"] = in_dir
    env["JOB_OUT"] = out_dir
    rc = run_streamed([sys.executable, "-u", script_path, *SCRIPT_ARGS], cwd=JOB_ROOT, env=env)
    print(f"@@COLAB_GPU_EXIT@@ {rc}", flush=True)
    pack_out(out_dir, out_tgz)


if __name__ == "__main__":
    main()
EOF

# Allocate a named Colab session with timeout watchdog and retries.
allocating=yes
colab_live_phase "allocating $MODEL (session $SESSION)"
colab_new_with_retry "$SESSION" "$work_tmp/new.log" "colab-gpu" ${ACCEL_FLAGS[@]+"${ACCEL_FLAGS[@]}"}
new_rc=$?
allocating=no
if [ "$new_rc" -ne 0 ]; then
  FAILURE=no_gpu
  write_final_record failed "$new_rc"
  prune_records
  exit "$new_rc"
fi
session_created=yes

# Uploading into a missing remote directory is a 500 (seen live), so create the job dirs first.
prep_py="$work_tmp/prep.py"
cat > "$prep_py" <<'EOF'
import os
root = os.environ.get("JOB_ROOT", "/content/job")
os.makedirs(os.path.join(root, "in"), exist_ok=True)
os.makedirs(os.path.join(root, "out"), exist_ok=True)
print("@@" + "COLAB_GPU_READY@@", flush=True)
EOF
prep_silence=${COLAB_PREP_SILENCE:-180}
io_limit=${COLAB_IO_LIMIT:-1800}
colab_live_phase 'preparing the VM'
colab_run "$work_tmp/prep.log" silence "$prep_silence" exec -s "$SESSION" -f "$prep_py" --timeout 120
colab_fail_if_stalled colab-gpu prep "$work_tmp/prep.log" silence "$prep_silence"
if ! grep -q '^@@COLAB_GPU_READY@@' "$work_tmp/prep.log"; then
  printf 'colab-gpu: could not prepare /content/job on the VM:\n' >&2
  tail -10 "$work_tmp/prep.log" >&2
  stop_session
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
fi

if [ "$has_in" = yes ]; then
  input_size=$(wc -c < "$work_tmp/in.tgz" | LC_ALL=C awk '{
    if ($1 >= 1000000) printf "%.3g MB", $1 / 1000000
    else if ($1 >= 1000) printf "%.3g KB", $1 / 1000
    else printf "%d B", $1
  }')
  colab_live_phase "uploading inputs ($input_size)"
  if ! colab_run "$work_tmp/upload_in.log" wall "$io_limit" upload -s "$SESSION" "$work_tmp/in.tgz" /content/job/in.tgz; then
    colab_fail_if_stalled colab-gpu 'input upload' "$work_tmp/upload_in.log" wall "$io_limit"
    cat "$work_tmp/upload_in.log" >&2
    stop_session
    FAILURE=error
    write_final_record failed 1
    prune_records
    exit 1
  fi
fi

if ! colab_run "$work_tmp/upload_script.log" wall "$io_limit" upload -s "$SESSION" "$script_path" "/content/job/$script_base"; then
  colab_fail_if_stalled colab-gpu 'script upload' "$work_tmp/upload_script.log" wall "$io_limit"
  cat "$work_tmp/upload_script.log" >&2
  stop_session
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
fi

exec_log="$work_tmp/exec.log"
exec_limit=$(colab_exec_limit "$TIMEOUT")
colab_live_phase running
colab_exec_logged "$exec_log" '^@@COLAB_GPU_(EXIT|OUT)@@' "$exec_limit" -s "$SESSION" -f "$driver_py" --timeout "$TIMEOUT"
exec_rc=$?

cp -- "$exec_log" "$out_path/colab.log" 2>/dev/null || :
colab_fail_if_stalled colab-gpu job "$exec_log" silence "$exec_limit"

script_rc=$(sed -n 's/^@@COLAB_GPU_EXIT@@ \(-*[0-9][0-9]*\)$/\1/p' "$exec_log" | tail -n 1)
if [ -z "$script_rc" ]; then
  stop_session
  printf 'colab-gpu: missing exit marker (colab exec rc=%s); last remote output:\n' "$exec_rc" >&2
  tail -15 "$exec_log" >&2
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
fi

download_ok=yes
if ! colab_run "$work_tmp/download.err" wall "$io_limit" download -s "$SESSION" /content/job/out.tgz "$work_tmp/out.tgz"; then
  colab_fail_if_stalled colab-gpu download "$work_tmp/download.err" wall "$io_limit"
  download_ok=no
elif ! tar -xzf "$work_tmp/out.tgz" -C "$out_path" 2>>"$work_tmp/download.err"; then
  download_ok=no
fi

cp -- "$exec_log" "$out_path/colab.log" 2>/dev/null || :
stop_session

if [ "$download_ok" != yes ]; then
  cat "$work_tmp/download.err" >&2
  FAILURE=error
  final_rc=$script_rc
  [ "$final_rc" -eq 0 ] && final_rc=1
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
