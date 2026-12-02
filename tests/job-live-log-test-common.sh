#!/bin/bash
# Capture the real relay PID before exec so a restricted sandbox can still
# check for leaks when it disallows ps. On normal hosts verify the command too.
setup_live_log_process_checks() {
  export STUB_REAL_AWK
  STUB_REAL_AWK=$(command -v awk) || exit 1
  cat > "$TEMP/bin/awk" <<'STUB'
#!/bin/bash
if [ "${1:-}" = -v ] && [[ ${2:-} == marker=* ]]; then
  log=$4
  if [ "$3" = -W ]; then log=$6; fi
  printf '%s\n' "$$" >> "$log.test-pids"
fi
exec "$STUB_REAL_AWK" "$@"
STUB
  chmod +x "$TEMP/bin/awk"
  if ps -ww -p "$$" -o command= >/dev/null 2>&1; then
    can_ps=yes
  else
    can_ps=no
    printf '  ps unavailable; checking captured process IDs with kill -0\n'
  fi
}

live_log_processes() {
  local pid_file=$1 unique_path=$2 pid command
  if [ ! -s "$pid_file" ]; then
    printf 'missing process IDs in %s\n' "$pid_file"
    return 1
  fi
  while IFS= read -r pid; do
    if [ "$can_ps" = yes ]; then
      command=$(ps -ww -p "$pid" -o command= 2>/dev/null)
      if [[ $command == *"$unique_path"* ]]; then printf '%s\n' "$pid"; fi
    elif kill -0 "$pid" 2>/dev/null; then
      printf '%s\n' "$pid"
    fi
  done < "$pid_file"
}

expect_live_log_running() {
  local pids
  if pids=$(live_log_processes "$@") && [ -n "$pids" ]; then
    ok 'live log process is running before SIGTERM'
  else
    bad "live log process was not observed before SIGTERM ($1)"
  fi
}
