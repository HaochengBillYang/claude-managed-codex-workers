#!/bin/bash
# Prints Gemini (agy) rate-limit status from a shared snapshot, refreshed by
# `agy usage --json` (older agy: `agy --print "/usage"`).
# Last line is machine-readable: STATUS=OK|THROTTLE|SQUEEZE|BLOCKED|UNKNOWN [UNTIL=..] [REASON=..]
set -u
script_dir=$(cd "$(dirname "$0")" && pwd)
. "$script_dir/portable.sh"   # Windows: jq shim (no-op elsewhere)
source "$script_dir/usage-cache.sh"
OUT=${GEMINI_USAGE_FILE:-$HOME/.claude/gemini-usage.json}
JQ=$(command -v jq) || JQ=/usr/bin/jq

# Without jq nothing below can read agy's answer or the cache: say so, and never call agy.
"$JQ" -n 1 >/dev/null 2>&1 || {
  echo "Gemini usage unavailable (jq not found: winget install jqlang.jq / brew install jq)."
  echo "STATUS=UNKNOWN REASON=no_jq"
  exit 0
}

iso_to_epoch() {
  local ts=$1
  date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null \
    || date -u -d "$ts" +%s 2>/dev/null
}
fmt() {
  date -r "$1" '+%a %b %d %H:%M' 2>/dev/null \
    || date -d "@$1" '+%a %b %d %H:%M' 2>/dev/null
}
isnum() { case ${1:-} in ''|*[!0-9]*) return 1;; esac; }

win() { # bucket_json window_minutes -> sets U (used %), R (reset epoch), E (elapsed %)
  local bj=$1 w=$2
  local u rt r
  u=$("$JQ" -r '100 * (1 - .remaining_fraction) | round | if . < 0 then 0 elif . > 100 then 100 else . end' <<<"$bj" 2>/dev/null)
  rt=$("$JQ" -r '.reset_time' <<<"$bj" 2>/dev/null)
  r=$(iso_to_epoch "$rt")
  isnum "$u" || return 1
  isnum "$r" || return 1
  if [ "$r" -gt 0 ] && [ "$NOW" -ge "$r" ]; then
    u=0
    r=$(( r + w * 60 ))
  fi
  U=$u
  R=$r
  E=$(( w > 0 ? (100 - (R - NOW) * 100 / (w * 60)) : 0 ))
  [ "$E" -lt 0 ] && E=0
  return 0
}

# Keep the source buckets so a reset after the query is reflected at print time.
# Some tiers (seen on Windows, 2026-12-05) have only a weekly bucket: then b5h is empty.
parse_cache() {
  cache=$("$JQ" -cse '
    def valid_bucket: (.remaining_fraction | type == "number") and (.reset_time | type == "string");
    select(length == 1) | .[0]
    | select((.updated | type == "number" and . >= 0 and floor == .)
        and (.buckets | type == "array" and (length == 1 or length == 2))
        and ([.buckets[] | select(.window == "5h" and valid_bucket)] | length) == (.buckets | length - 1)
        and ([.buckets[] | select(.window == "weekly" and valid_bucket)] | length == 1))
  ') || return 1
  updated=$("$JQ" -r '.updated' <<<"$cache")
  b5h=$("$JQ" -c '.buckets[] | select(.window == "5h")' <<<"$cache")
  bwk=$("$JQ" -c '.buckets[] | select(.window == "weekly")' <<<"$cache")
  { [ -z "$b5h" ] || isnum "$(iso_to_epoch "$("$JQ" -r '.reset_time' <<<"$b5h")")"; } &&
    isnum "$(iso_to_epoch "$("$JQ" -r '.reset_time' <<<"$bwk")")"
}

read_cache() {
  updated=0
  parse_cache 2>/dev/null < "$OUT" || { updated=0; return 1; }
}

print_unknown() {
  echo "${2:-Gemini usage unavailable (refreshing).}"
  echo "STATUS=UNKNOWN REASON=${1:-refreshing}"
}

print_cache() {
  NOW=$(date +%s)
  if [ -n "$b5h" ]; then win "$b5h" 300 || return 1; PU=$U; PR=$R; else PU=0; PR=$NOW; fi
  win "$bwk" 10080 || return 1; WU=$U; WR=$R; WE=$E
  if [ "$(( NOW - updated ))" -lt 60 ]; then
    echo "Gemini usage (live)"
  else
    echo "Gemini usage (snapshot $(( (NOW - updated) / 60 )) min old)"
  fi
  if [ -n "$b5h" ]; then echo "  5-hour window: ${PU}% used, resets $(fmt "$PR")"; else echo "  5-hour window: none on this tier"; fi
  echo "  Weekly window: ${WU}% used (${WE}% of week elapsed), resets $(fmt "$WR")"

  ahead=$(( WU - WE ))
  SQUEEZE_MAX=${CODEX_SQUEEZE_MAX:-97}
  if [ "$PU" -ge "$SQUEEZE_MAX" ]; then
    echo "STATUS=BLOCKED UNTIL=$PR REASON=5h_limit"
  elif [ "$PU" -ge 90 ] && [ "$WU" -lt 95 ]; then
    echo "STATUS=SQUEEZE UNTIL=$PR REASON=5h=${PU}%"
  elif [ "$WU" -ge 95 ]; then
    echo "STATUS=BLOCKED UNTIL=$WR REASON=weekly_limit"
  else
    if [ "$PU" -ge 70 ] || [ "$ahead" -gt 15 ]; then
      echo "STATUS=THROTTLE REASON=5h=${PU}%,weekly_ahead_of_pace_by=${ahead}pts"
    else
      echo "STATUS=OK"
    fi
  fi
  return 0
}

# The last completed attempt is separate from the last successful snapshot.
# A live caller joining an in-flight refresh must see its failure, even if we
# still have usable old numbers for the pane.
print_result() {
  local result=$1 reason message
  reason=$("$JQ" -r '.reason // empty' <<<"$result" 2>/dev/null)
  message=$("$JQ" -r '.message // empty' <<<"$result" 2>/dev/null)
  if [ -z "$reason" ] && read_cache && print_cache; then return 0; fi
  print_unknown "$reason" "$message"
}

find_agy() {
  local win_agy="${LOCALAPPDATA:-$HOME/AppData/Local}/agy/bin/agy.exe"   # Windows installer location (not on PATH by default)
  if [ -n "${AGY_BIN:-}" ]; then agy=$AGY_BIN
  elif [ -x "$HOME/.local/bin/agy" ]; then agy=$HOME/.local/bin/agy
  elif command -v agy >/dev/null 2>&1; then agy=$(command -v agy)
  elif [ -x "$win_agy" ]; then agy=$win_agy
  else   # winget install Google.AntigravityCLI (its Links alias is invisible to Git Bash)
    agy=$(ls "${LOCALAPPDATA:-$HOME/AppData/Local}"/Microsoft/WinGet/Packages/Google.AntigravityCLI_*/agy.exe 2>/dev/null | head -1)
    agy=${agy:-agy}
  fi
}

# Every invocation, including --live, must suppress Google login tabs and have a time limit.
ask_agy() {
  PATH="$script_dir/no-browser:$PATH" usage_limited "${GEMINI_USAGE_TIMEOUT:-60}" "$agy" "$@" 2>&1 </dev/null
}
login_problem() {
  printf '%s\n' "$1" | grep -qiE 'sign in|log in|authentication (required|failed|interrupted)' &&
    ! "$JQ" -se 'length == 1' <<<"$1" >/dev/null 2>&1
}

query() {
  local agy out rc candidate remaining deadline=$((SECONDS + ${GEMINI_USAGE_TIMEOUT:-60}))
  find_agy

  # Newer agy (Windows 1.5.x) has a `usage` subcommand; older builds took the /usage slash command.
  # Fall back only when the subcommand fails or is not an agy JSON reply (an old agy's help text),
  # and never after a timeout or a failed sign-in, which a second call would only repeat.
  # MSYS_NO_PATHCONV keeps Git Bash from turning "/usage" into C:/Program Files/Git/usage, which
  # agy then answers as a prompt (a real model call, ~20k tokens) instead of the slash command.
  out=$(ask_agy usage --json)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    "$JQ" -e 'type == "object" and has("status")' <<<"$out" >/dev/null 2>&1 || rc=1
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && login_problem "$out"; then
    rc=125
  fi
  case $rc in
    0|124|125) ;;
    *) remaining=$((deadline - SECONDS))
       [ "$remaining" -ge 1 ] || remaining=1
       out=$(GEMINI_USAGE_TIMEOUT=$remaining MSYS_NO_PATHCONV=1 ask_agy --print "/usage" --output-format json); rc=$? ;;
  esac
  if [ "$rc" -eq 124 ]; then
    reason=timeout; message="Gemini usage unavailable (agy did not answer in time)."
  elif [ "$rc" -ne 0 ]; then
    if login_problem "$out"; then
      reason=not_signed_in; message="Gemini usage unavailable (not signed in, or offline)."
    else
      reason=agy_failed; message="Gemini usage unavailable (agy exit $rc)."
    fi
  elif [ -z "$out" ]; then
    reason=empty_output; message="Gemini usage unavailable (empty output)."
  elif candidate=$("$JQ" -cse --argjson now "$(date +%s)" '
      select(length == 1) | .[0] | select(.status == "SUCCESS")
      | [.command.data.groups[]?.buckets[]?] as $buckets
      | {updated: $now, buckets: [([$buckets[] | select(.window == "5h")][0] // empty),
                                  ([$buckets[] | select(.window == "weekly")][0] // empty)]}
    ' <<<"$out" 2>/dev/null) && parse_cache <<<"$candidate" 2>/dev/null && usage_write "$OUT" "$cache"; then
    reason=; message=
  else
    reason=unreadable_usage; message="Gemini usage output unreadable."
  fi
}

refresh() {
  local mode=$1 rc joined result previous reason message now
  while :; do
    previous=$(cat "$OUT.result" 2>/dev/null) || previous=
    usage_lock "$OUT"
    rc=$?
    if [ "$rc" -eq 0 ]; then break; fi
    if [ "$mode" = background ]; then return 0; fi
    if [ "$rc" -ne 1 ]; then print_unknown agy_failed "Gemini usage unavailable (refresh lock failed)."; return 0; fi
    joined=$lock_pid
    while [ -d "$lock/$joined" ] && usage_pid_alive "$joined" &&
      [ -z "$(find "$lock/$joined" -maxdepth 0 -mmin +5 2>/dev/null)" ]; do sleep 0.1; done
    result=$(cat "$OUT.result" 2>/dev/null) || result=
    if [ "$("$JQ" -r '.owner // empty' <<<"$result" 2>/dev/null)" = "$joined" ] ||
       { [ -n "$result" ] && [ "$result" != "$previous" ]; }; then
      print_result "$result"
      return 0
    fi
    # The owner died without publishing a result. Try to take over the lock.
  done
  trap usage_unlock EXIT
  trap 'exit 1' HUP INT TERM
  now=$(date +%s)
  if [ "$mode" = background ]; then
    usage_attempt_recent "$OUT" "$now" && return 0
    if read_cache && [ "$(( now - updated ))" -lt 300 ]; then return 0; fi
  fi
  if ! usage_write "$OUT.attempt" "$now"; then
    [ "$mode" = live ] && print_unknown agy_failed "Gemini usage unavailable (refresh cache failed)."
    return 0
  fi
  query
  result=$("$JQ" -cn --argjson owner "$$" --arg reason "$reason" --arg message "$message" \
    '{owner: $owner, reason: $reason, message: $message}')
  usage_write "$OUT.result" "$result"
  if [ "$mode" = live ]; then
    if [ -z "$reason" ]; then print_cache; else print_unknown "$reason" "$message"; fi
  fi
  return 0
}

case ${1:-} in
  --refresh) refresh background; exit 0 ;;
  --refresh-live) refresh live; exit 0 ;;
  --live)
    # Keep the query alive even if its caller is interrupted.
    set -m
    nohup "$0" --refresh-live </dev/null &
    wait "$!"
    exit 0 ;;
  '') ;;
  *) echo "Usage: $0 [--live]" >&2; exit 2 ;;
esac

NOW=$(date +%s)
if read_cache && [ "$(( NOW - updated ))" -lt 300 ]; then print_cache; exit 0; fi
refresher=
if ! usage_attempt_recent "$OUT" "$NOW"; then
  refresher=$(usage_detach "$0" --refresh)
fi
if [ "$updated" -gt 0 ] && [ "$(( NOW - updated ))" -lt 1800 ]; then print_cache; exit 0; fi

# Cold or expired cache: give a refresh at most four seconds (Windows: ten, because agy.exe takes
# 3-7 s there, and an UNKNOWN answer makes codex-queue.sh skip Gemini), including when
# another session already owns the lock. Its detached query can finish later.
cold_wait=4
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) cold_wait=10 ;; esac
deadline=$(( SECONDS + cold_wait ))
while [ "$SECONDS" -lt "$deadline" ]; do
  if [ -d "$OUT.lock" ] || { [ -n "$refresher" ] && kill -0 "$refresher" 2>/dev/null; }; then
    sleep 0.1
  else
    break
  fi
done
NOW=$(date +%s)
if read_cache && [ "$(( NOW - updated ))" -lt 1800 ]; then print_cache; exit 0; fi
# A successful but expired snapshot cannot be used here, even if it was the
# last completed attempt. Keep the last failure reason, if any.
result=$(cat "$OUT.result" 2>/dev/null) || result=
print_unknown "$("$JQ" -r '.reason // empty' <<<"$result" 2>/dev/null)" \
  "$("$JQ" -r '.message // empty' <<<"$result" 2>/dev/null)"
