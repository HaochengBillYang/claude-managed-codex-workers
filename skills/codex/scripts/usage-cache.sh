#!/bin/bash
# Shared helpers for usage caches. Source from the script that owns the refresh.
usage_pid_alive() {
  kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1
}

usage_lock() {
  local entry pid misses=0
  lock=$1.lock
  owner=$lock/$$
  lock_pid=
  mkdir -p "$(dirname "$lock")" || return 2
  while :; do
    if mkdir "$lock" 2>/dev/null; then
      # Another contender may reclaim the empty directory before we publish our PID.
      # Query only when our PID is the sole published claim.
      if mkdir "$owner" 2>/dev/null; then
        set -- "$lock"/*
        if [ "$#" -eq 1 ] && [ "$1" = "$owner" ]; then return 0; fi
        rmdir "$owner" || return 2
      fi
    elif [ ! -d "$lock" ]; then
      # A concurrent release can leave no directory after mkdir failed.
      misses=$(( misses + 1 ))
      [ "$misses" -lt 3 ] || return 2
      continue
    fi
    misses=0
    for entry in "$lock"/*; do
      [ -e "$entry" ] || continue
      [ -d "$entry" ] || return 2
      pid=${entry##*/}
      case $pid in ''|0|*[!0-9]*) return 2 ;; esac
      # Queries are time-limited, so a claim older than 5 min is a leftover whose PID was
      # reused (after a restart), or an owner the Mac slept through. Neither may block forever.
      if usage_pid_alive "$pid" && [ -z "$(find "$entry" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then
        lock_pid=$pid; return 1
      fi
      rmdir "$entry" 2>/dev/null || :
    done
    # rmdir only succeeds if no owner has published its PID.
    rmdir "$lock" 2>/dev/null || :
  done
}

usage_unlock() {
  if [ -n "${usage_tmp:-}" ]; then rm -f "$usage_tmp"; fi
  if rmdir "$owner" 2>/dev/null; then rmdir "$lock" 2>/dev/null || :; fi
}

# On Windows, a rename onto a file fails while a native program (jq.exe) has it open: retry briefly.
usage_replace() {
  local tries=1
  case $(uname -s) in MINGW*|MSYS*|CYGWIN*) tries=10 ;; esac
  while ! mv -f "$1" "$2" 2>/dev/null; do
    tries=$(( tries - 1 ))
    [ "$tries" -gt 0 ] || return 1
    sleep 0.1
  done
}

usage_write() {
  local file=$1 data=$2
  mkdir -p "$(dirname "$file")" || return 1
  usage_tmp=$(mktemp "$file.XXXXXX") || return 1
  if printf '%s\n' "$data" > "$usage_tmp" && usage_replace "$usage_tmp" "$file"; then
    usage_tmp=
    return 0
  fi
  rm -f "$usage_tmp"
  usage_tmp=
  return 1
}

# Run a query with a time limit: a hung CLI would otherwise hold the shared lock, and stop
# usage updates in every session. Returns 124 on timeout. Passes stdin and stdout through.
usage_limited() {
  local limit=$(( SECONDS + $1 )) pid
  shift
  "$@" <&0 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$SECONDS" -ge "$limit" ]; then
      kill -TERM "$pid" 2>/dev/null
      sleep 1
      kill -KILL "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 0.1
  done
  wait "$pid"
}

# A separate process group and closed standard streams let the poller exit or
# time out without interrupting the refresh or keeping its output pipe open.
usage_detach() (
  set -m
  nohup "$@" </dev/null >/dev/null 2>&1 &
  echo $!
)

usage_attempt_recent() {
  local last
  last=$(cat "$1.attempt" 2>/dev/null) || return 1
  case $last in ''|*[!0-9]*) return 1 ;; esac
  [ "$(( $2 - last ))" -lt 120 ]
}

# A malformed resets cache is treated as missing.
codex_resets_updated() {
  local updated
  updated=$(jq -ser 'select(length == 1) | .[0]
    | select(.available | type == "number" and . >= 0 and floor == .)
    | .updated | select(type == "number" and . >= 0 and floor == .)' "$1" 2>/dev/null) || updated=0
  echo "$updated"
}

# The same validation applies to both the log snapshots and the app-server cache.
CODEX_VALID_LIMITS='def valid_window:
  type == "object" and (.used_percent | type == "number" and . >= 0)
  and (.resets_at | type == "number" and . >= 0 and floor == .)
  and (.window_minutes == null or (.window_minutes | type == "number" and . >= 0 and floor == .));
  select(type == "object" and (.limit_id == null or .limit_id == "codex")
    and (.primary | valid_window) and (.secondary | valid_window))'

codex_limits_cache() {
  jq -cse "select(length == 1) | .[0] | $CODEX_VALID_LIMITS | select(.updated | type == \"number\" and . >= 0 and floor == .)" "$1" 2>/dev/null
}
