#!/bin/bash
# Shared Colab CLI plumbing sourced by colab-llm.sh and colab-gpu.sh.
# bash 3.2 compatible; works with BSD and GNU tools.
. "$(dirname "${BASH_SOURCE[0]}")/portable.sh"   # Windows: jq shim (no-op elsewhere)
. "$(dirname "${BASH_SOURCE[0]}")/usage-cache.sh"

COLAB_CHILD_PID=
COLAB_WATCHDOG_PID=
COLAB_STARTING=no
COLAB_INTERRUPTED=no
COLAB_TIMED_OUT=no

# Resolve COLAB and JQ binaries; respects $COLAB_BIN override.
colab_resolve_bin() {
  local local_colab="$HOME/.local/bin/colab"
  if [ -n "${COLAB_BIN:-}" ]; then
    COLAB=$COLAB_BIN
  elif [ -x "$local_colab" ]; then
    COLAB=$local_colab
  else
    COLAB=$(command -v colab || echo "$local_colab")
  fi
  if [ -z "${JQ:-}" ]; then
    JQ=$(command -v jq) || JQ=/usr/bin/jq
  fi
}

# Usage: colab_run <log_file> <wall|silence> <limit_seconds> <subcommand> [args...]
colab_run() {
  local log_file=$1 mode=$2 limit=$3 timeout_flag="$1.timedout"
  shift 3
  COLAB_TIMED_OUT=no
  [ -n "${COLAB:-}" ] || colab_resolve_bin
  : > "$log_file" || return 1
  rm -f -- "$timeout_flag"
  COLAB_STARTING=yes
  # /content/... is a path on the VM: Git Bash must not turn it into C:/Program Files/Git/content/...
  MSYS2_ARG_CONV_EXCL='/content/' COLAB_CLI_REQUEST_TIMEOUT=300 "$COLAB" "$@" >> "$log_file" 2>&1 &
  COLAB_CHILD_PID=$!
  colab_start_watchdog "$mode" "$limit" "$log_file" "$timeout_flag"
  colab_started
  colab_wait_child "$timeout_flag"
}

colab_exec_logged() {
  local exec_log=$1 marker=$2 limit=$3 rc timeout_flag="$1.timedout"
  shift 3
  COLAB_TIMED_OUT=no
  : > "$exec_log" || return 1
  rm -f -- "$timeout_flag"

  LIVE_LOG_STARTING=yes
  if job_live_log_open "$marker" "$exec_log"; then
    COLAB_CLI_REQUEST_TIMEOUT=300 "$COLAB" exec "$@" >&8 8>&- 2>&1 &
    COLAB_CHILD_PID=$!
    colab_start_watchdog silence "$limit" "$exec_log" "$timeout_flag"
  fi
  job_live_log_started
  [ -n "$COLAB_CHILD_PID" ] || return 1

  colab_wait_child "$timeout_flag"
  rc=$?
  job_live_log_wait
  return "$rc"
}

colab_wait_child() {
  local timeout_flag=${1:-} rc
  wait "$COLAB_CHILD_PID"
  rc=$?
  COLAB_CHILD_PID=
  colab_stop_watchdog
  COLAB_TIMED_OUT=no
  if [ -n "$timeout_flag" ] && [ -f "$timeout_flag" ]; then
    rm -f -- "$timeout_flag"
    COLAB_TIMED_OUT=yes
    rc=124
  fi
  return "$rc"
}

# Act on signals deferred while publishing the CLI and watchdog PIDs.
colab_started() {
  COLAB_STARTING=no
  if [ "$COLAB_INTERRUPTED" = yes ]; then COLAB_INTERRUPTED=no; on_signal; fi
}

colab_watchdog_cancel() {
  watchdog_cancelled=yes
  # A signal between launching sleep and assigning its PID is handled once
  # colab_watchdog_pause has published the PID.
  if [ -n "$watchdog_sleep_pid" ]; then
    kill -TERM "$watchdog_sleep_pid" 2>/dev/null
    wait "$watchdog_sleep_pid" 2>/dev/null
    exit 0
  fi
}

colab_watchdog_pause() {
  if [ "$watchdog_cancelled" = yes ]; then exit 0; fi
  sleep "$1" &
  watchdog_sleep_pid=$!
  if [ "$watchdog_cancelled" = yes ]; then colab_watchdog_cancel; fi
  wait "$watchdog_sleep_pid" 2>/dev/null
  watchdog_sleep_pid=
}

# Start a watchdog for the current CLI child. Silence is measured in bytes of
# the unfiltered log. The wall-clock deadline ignores all output.
colab_start_watchdog() {
  local mode=$1 limit=$2 log_file=$3 timeout_flag=$4 target_pid=$COLAB_CHILD_PID
  case $limit in ''|*[!0-9]*) return 0 ;; esac
  limit=$((10#$limit))
  if ! [ "$limit" -gt 0 ] 2>/dev/null; then return 0; fi
  (
    watchdog_sleep_pid=
    watchdog_cancelled=no
    trap colab_watchdog_cancel TERM
    deadline=$((SECONDS + limit))
    size=
    while kill -0 "$$" 2>/dev/null && kill -0 "$target_pid" 2>/dev/null; do
      if [ "$mode" = silence ]; then
        current_size=$(wc -c < "$log_file") || exit 1
        if [ "$current_size" != "$size" ]; then
          size=$current_size
          deadline=$((SECONDS + limit))
        fi
      fi
      if [ "$SECONDS" -ge "$deadline" ]; then
        if [ "$watchdog_cancelled" = no ] && kill -0 "$target_pid" 2>/dev/null; then
          : > "$timeout_flag"
          colab_terminate_child "$target_pid" colab_watchdog_pause
        fi
        break
      fi
      colab_watchdog_pause 1
    done
  ) 8>&- &
  COLAB_WATCHDOG_PID=$!
}

colab_stop_watchdog() {
  if [ -n "${COLAB_WATCHDOG_PID:-}" ]; then
    kill -TERM "$COLAB_WATCHDOG_PID" 2>/dev/null
    wait "$COLAB_WATCHDOG_PID" 2>/dev/null
    COLAB_WATCHDOG_PID=
  fi
}

colab_terminate_child() {
  local pid=$1 pause=${2:-sleep} deadline=$((SECONDS + 5))
  kill -TERM "$pid" 2>/dev/null
  while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
    "$pause" 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null
  fi
}

colab_kill_children() {
  colab_stop_watchdog
  if [ -n "${COLAB_CHILD_PID:-}" ]; then
    colab_terminate_child "$COLAB_CHILD_PID"
    wait "$COLAB_CHILD_PID" 2>/dev/null
    COLAB_CHILD_PID=
  fi
}

colab_live_phase() {
  if [ -n "${live_log:-}" ]; then printf 'colab: %s\n' "$*" >> "$live_log"; fi
}

colab_exec_limit() {
  local timeout=$1 grace=${COLAB_EXEC_GRACE:-120}
  case $grace in *[!0-9]*) grace=120 ;; esac
  printf '%s\n' "$((10#$timeout + 10#$grace))"
}

colab_report_stall() {
  local caller=$1 step=$2 log_file=$3 mode=$4 limit=$5 reason last_line
  if [ "$mode" = silence ]; then
    reason="no output for ${limit}s"
  else
    reason="exceeded ${limit}s wall-clock limit"
  fi
  colab_live_phase "$step hung, $reason; stopping"
  last_line=$(tail -n 1 "$log_file")
  if [ -n "$last_line" ]; then reason="$reason after: $last_line"; fi
  printf '%s: %s step hung (%s); stopped it\n' "$caller" "$step" "$reason" >&2
}

colab_fail_if_stalled() {
  if [ "$COLAB_TIMED_OUT" != yes ]; then return 0; fi
  colab_report_stall "$@"
  FAILURE=stalled
  stop_session
  write_final_record failed 124
  prune_records
  exit 124
}

# Bound the best-effort stop of our own named session, including on a lost connection.
colab_stop_own() {
  local session=$1
  local caller=${2:-colab}
  local COLAB_TIMED_OUT=no
  if ! colab_run "$work_tmp/stop.log" wall "${COLAB_STOP_LIMIT:-120}" stop -s "$session"; then
    printf '%s: could not stop session %s; check `colab sessions` (a leftover session blocks the free GPU)\n' \
      "$caller" "$session" >&2
    return 1
  fi
  return 0
}

# Allocate a named Colab session with per-attempt timeout watchdog and exponential backoff retries.
# Usage: colab_new_with_retry <session> <log_file> <caller> [accel_flags...]
colab_new_with_retry() {
  local session=$1
  local log_file=$2
  local caller=$3
  shift 3
  [ -n "${COLAB:-}" ] || colab_resolve_bin

  local alloc_timeout=${COLAB_ALLOC_TIMEOUT:-900}
  local retry_base=${COLAB_RETRY_WAIT:-60}
  local waits=(1 2 4)
  local attempt=0
  local max_retries=3
  local new_rc wait_sec

  while :; do
    colab_run "$log_file" wall "$alloc_timeout" new -s "$session" "$@"
    new_rc=$?
    if [ "$COLAB_TIMED_OUT" = yes ]; then
      printf '%s: colab new timed out after %ss\n' "$caller" "$alloc_timeout" >> "$log_file"
    fi

    if [ "$new_rc" -eq 0 ]; then
      return 0
    fi

    # A failed or timed-out `new` may still have created the session on the server;
    # stop only our own named session so it cannot block the free GPU.
    colab_stop_own "$session" "$caller" || true
    if [ "$attempt" -ge "$max_retries" ]; then
      cat "$log_file" >&2
      return "$new_rc"
    fi

    wait_sec=$(( retry_base * waits[attempt] ))
    attempt=$(( attempt + 1 ))
    printf '%s: allocation attempt %d failed; retrying in %ds\n' "$caller" "$attempt" "$wait_sec" >&2
    if [ "$wait_sec" -gt 0 ]; then
      COLAB_STARTING=yes
      sleep "$wait_sec" &
      COLAB_CHILD_PID=$!
      colab_started
      colab_wait_child
    fi
  done
}

# Keep at most 50 finished run records in $1.
colab_prune_records() (
  local runs_dir=$1
  LC_ALL=C
  shopt -s nullglob
  records=("$runs_dir"/*.json)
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
