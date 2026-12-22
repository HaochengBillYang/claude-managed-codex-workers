#!/bin/bash
# Shared line relay for the remote runners. The caller owns the producer PID.
LIVE_LOG_PID=
LIVE_LOG_STARTING=no
LIVE_LOG_INTERRUPTED=no

job_live_log_open() {
  local marker=$1 raw_log=${2:-} fifo="$work_tmp/live.fifo"
  [ -p "$fifo" ] || mkfifo "$fifo" || return 1

  # mawk otherwise waits to fill an input buffer on pipes, even with fflush().
  local awk_options=()
  if awk -W version </dev/null 2>&1 | grep -q '^mawk '; then
    awk_options=(-W interactive)
  fi

  # Hold both ends while launching so neither child blocks opening the FIFO.
  # The relay closes its inherited writer as soon as it has opened the reader.
  exec 8<>"$fifo" || return 1
  LC_ALL=C awk -v marker="$marker" ${awk_options[@]+"${awk_options[@]}"} '
    BEGIN {
      live_log = ARGV[1]
      raw_log = ARGV[2]
      delete ARGV[1]
      delete ARGV[2]
    }
    { sub(/\r$/, "") }   # a native Windows CLI ends lines with CRLF, which would break the markers
    raw_log != "" { print >> raw_log; fflush(raw_log) }
    $0 !~ marker { print >> live_log; fflush(live_log) }
  ' "$live_log" "$raw_log" <"$fifo" 8>&- &
  LIVE_LOG_PID=$!
}

# Act on a signal received while publishing the relay and producer PIDs.
job_live_log_started() {
  exec 8>&-
  LIVE_LOG_STARTING=no
  if [ "$LIVE_LOG_INTERRUPTED" = yes ]; then LIVE_LOG_INTERRUPTED=no; on_signal; fi
}

job_live_log_wait() {
  [ -n "$LIVE_LOG_PID" ] || return 0

  # Let the relay drain to EOF. Bound the wait in case a producer subprocess
  # inherited the FIFO writer and kept it open after the producer exited.
  local deadline=$((SECONDS + 5))
  while kill -0 "$LIVE_LOG_PID" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
    sleep 0.05
  done
  if kill -0 "$LIVE_LOG_PID" 2>/dev/null; then
    kill -KILL "$LIVE_LOG_PID" 2>/dev/null
  fi
  wait "$LIVE_LOG_PID" 2>/dev/null
  LIVE_LOG_PID=
}

job_print_last_progress() {
  local summary
  summary=$("$SCRIPT_DIR/job-progress.sh" "$live_log")
  if [ -n "$summary" ]; then
    printf 'last progress: %s\n' "$summary" >&2
  fi
}
