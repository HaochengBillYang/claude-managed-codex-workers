#!/bin/bash
# Record process IDs without relying on ps, which some sandboxes disallow.
setup_colab_process_checks() {
  export STUB_REAL_SLEEP
  STUB_REAL_SLEEP=$(command -v sleep) || exit 1
  cat > "$TEMP/bin/sleep" <<'STUB'
#!/bin/bash
if [ -n "${COLAB_LOG:-}" ]; then
  printf 'sleep %s\n' "$$" >> "$COLAB_LOG.processes"
  # Only the watchdog's regular poll in these cases sleeps for one second.
  if [ "$1" = 1 ]; then printf 'watchdog %s\n' "$PPID" >> "$COLAB_LOG.processes"; fi
fi
exec "$STUB_REAL_SLEEP" "$@"
STUB
  chmod +x "$TEMP/bin/sleep"
}

expect_colab_processes_gone() {
  local dir=$1 process_file="$1/colab.log.processes" kind pid survivors=
  if ! grep -q '^stub ' "$process_file" || ! grep -q '^watchdog ' "$process_file" ||
     ! grep -q '^sleep ' "$process_file"; then
    bad "did not capture stub, watchdog and sleep PIDs for ${dir##*/}"
    return
  fi
  while read -r kind pid; do
    if kill -0 "$pid" 2>/dev/null; then survivors="$survivors $kind:$pid"; fi
  done < "$process_file"
  expect "${dir##*/} leaves no stub, watchdog or sleep process" "$survivors" ''
}

expect_colab_stall() {
  local dir=$1 runner=$2 rc=$3 elapsed=$4 max_seconds=$5 step=$6 reason=$7 log=$8
  local pid
  # Starting processes is much slower under Git Bash; the hung stubs run for 50-60 s, so this still proves a prompt stop.
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) max_seconds=$((max_seconds + 8)) ;; esac
  pid=$(jq -r '.pid' "$dir/runs"/*.json)
  expect "$step stall exits 124" "$rc" 124
  if [ "$elapsed" -lt "$max_seconds" ]; then
    ok "$step stall exits promptly (${elapsed}s)"
  else
    bad "$step stall took ${elapsed}s (limit for test: ${max_seconds}s)"
  fi
  expect "$step stall finalizes the run as failed/stalled" \
    "$(jq -r '"\(.status) \(.failure) \(.exit_code) \(.ended_at != null)"' "$dir/runs"/*.json)" 'failed stalled 124 true'
  expect "$step stall stops exactly its own session" \
    "$(grep ' stop ' "$dir/colab.log")" "TIMEOUT=300 stop -s $runner-$pid"
  if grep -Fq "$runner: $step step hung ($reason" "$dir/err"; then
    ok "$step stall reports its cause on stderr"
  else
    bad "$step stall did not report its cause on stderr ($(cat "$dir/err"))"
  fi
  expect "$step stall appends the stopping message to the live log" \
    "$(tail -n 1 "$log")" "colab: $step hung, $reason; stopping"
  expect_colab_processes_gone "$dir"
}
