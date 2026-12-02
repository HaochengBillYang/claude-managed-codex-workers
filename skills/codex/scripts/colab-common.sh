#!/bin/bash
# Shared Colab CLI plumbing sourced by colab-llm.sh and colab-gpu.sh.
# bash 3.2 compatible; works with BSD and GNU tools.

COLAB_CHILD_PID=
COLAB_WATCHDOG_PID=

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

# Run a colab command in the background with COLAB_CLI_REQUEST_TIMEOUT=300 so signals stay trappable.
colab_run() {
  [ -n "${COLAB:-}" ] || colab_resolve_bin
  COLAB_CLI_REQUEST_TIMEOUT=300 "$@" &
  COLAB_CHILD_PID=$!
  colab_wait_child
}

colab_exec_logged() {
  local exec_log=$1 marker=$2 rc
  shift 2
  : > "$exec_log" || return 1

  LIVE_LOG_STARTING=yes
  if job_live_log_open "$marker" "$exec_log"; then
    COLAB_CLI_REQUEST_TIMEOUT=300 "$COLAB" exec "$@" >&8 8>&- 2>&1 &
    COLAB_CHILD_PID=$!
  fi
  job_live_log_started
  [ -n "$COLAB_CHILD_PID" ] || return 1

  colab_wait_child
  rc=$?
  job_live_log_wait
  return "$rc"
}

colab_wait_child() {
  wait "$COLAB_CHILD_PID"
  local rc=$?
  COLAB_CHILD_PID=
  return "$rc"
}

# Terminate any active watchdog and child process (TERM, then KILL after 5s).
colab_kill_children() {
  if [ -n "${COLAB_WATCHDOG_PID:-}" ]; then
    kill -TERM "$COLAB_WATCHDOG_PID" 2>/dev/null
    wait "$COLAB_WATCHDOG_PID" 2>/dev/null
    COLAB_WATCHDOG_PID=
  fi
  if [ -n "${COLAB_CHILD_PID:-}" ]; then
    local deadline=$((SECONDS + 5))
    kill -TERM "$COLAB_CHILD_PID" 2>/dev/null
    while kill -0 "$COLAB_CHILD_PID" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.1
    done
    if kill -0 "$COLAB_CHILD_PID" 2>/dev/null; then
      kill -KILL "$COLAB_CHILD_PID" 2>/dev/null
    fi
    wait "$COLAB_CHILD_PID" 2>/dev/null
    COLAB_CHILD_PID=
  fi
}

# Stop only our own named session; never --all and never another session name.
colab_stop_own() {
  local session=$1
  local caller=${2:-colab}
  [ -n "${COLAB:-}" ] || colab_resolve_bin
  if ! COLAB_CLI_REQUEST_TIMEOUT=300 "$COLAB" stop -s "$session" >/dev/null 2>&1; then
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
  local timeout_flag="$log_file.timedout"
  local target_pid new_rc wait_sec

  while :; do
    rm -f -- "$timeout_flag"
    COLAB_CLI_REQUEST_TIMEOUT=300 "$COLAB" new -s "$session" "$@" > "$log_file" 2>&1 &
    COLAB_CHILD_PID=$!
    target_pid=$COLAB_CHILD_PID

    if [ "$alloc_timeout" -gt 0 ] 2>/dev/null; then
      (
        sleep_pid=
        trap 'kill "${sleep_pid:-$!}" 2>/dev/null; exit 0' TERM
        sleep "$alloc_timeout" &
        sleep_pid=$!
        wait "$sleep_pid" 2>/dev/null
        if kill -0 "$target_pid" 2>/dev/null; then
          : > "$timeout_flag"
          kill -TERM "$target_pid" 2>/dev/null
          deadline=$((SECONDS + 5))
          while kill -0 "$target_pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
            sleep 0.1
          done
          if kill -0 "$target_pid" 2>/dev/null; then
            kill -KILL "$target_pid" 2>/dev/null
          fi
        fi
      ) &
      COLAB_WATCHDOG_PID=$!
    fi

    wait "$COLAB_CHILD_PID"
    new_rc=$?
    COLAB_CHILD_PID=
    if [ -n "${COLAB_WATCHDOG_PID:-}" ]; then
      kill -TERM "$COLAB_WATCHDOG_PID" 2>/dev/null
      wait "$COLAB_WATCHDOG_PID" 2>/dev/null
      COLAB_WATCHDOG_PID=
    fi

    if [ -f "$timeout_flag" ]; then
      rm -f -- "$timeout_flag"
      printf '%s: colab new timed out after %ss\n' "$caller" "$alloc_timeout" >> "$log_file"
      [ "$new_rc" -eq 0 ] && new_rc=124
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
      sleep "$wait_sec" &
      COLAB_CHILD_PID=$!
      wait "$COLAB_CHILD_PID"
      COLAB_CHILD_PID=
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
