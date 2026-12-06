#!/bin/bash
# Prints Gemini (agy) rate-limit status from `agy usage --json` (older agy: `agy --print "/usage"`).
# Last line is machine-readable: STATUS=OK|THROTTLE|SQUEEZE|BLOCKED|UNKNOWN [UNTIL=..] [REASON=..]
set -u

LOCAL_AGY="$HOME/.local/bin/agy"
WIN_AGY="${LOCALAPPDATA:-$HOME/AppData/Local}/agy/bin/agy.exe"   # Windows installer location (not on PATH by default)
if [ -n "${AGY_BIN:-}" ]; then AGY=$AGY_BIN
elif [ -x "$LOCAL_AGY" ]; then AGY=$LOCAL_AGY
elif command -v agy >/dev/null 2>&1; then AGY=$(command -v agy)
elif [ -x "$WIN_AGY" ]; then AGY=$WIN_AGY
elif WINGET_AGY=$(ls "${LOCALAPPDATA:-$HOME/AppData/Local}"/Microsoft/WinGet/Packages/Google.AntigravityCLI_*/agy.exe 2>/dev/null | head -1) && [ -n "$WINGET_AGY" ]; then
  AGY=$WINGET_AGY   # winget install Google.AntigravityCLI (its Links alias is invisible to Git Bash)
else AGY=agy
fi
. "$(dirname "${BASH_SOURCE[0]}")/portable.sh"   # Windows: jq shim (no-op elsewhere)
JQ=$(command -v jq) || JQ=/usr/bin/jq
NOW=$(date +%s)

# Without jq nothing below can read agy's answer: say so, and never call agy.
"$JQ" -n 1 >/dev/null 2>&1 || {
  echo "Gemini usage unavailable (jq not found: winget install jqlang.jq / brew install jq)."
  echo "STATUS=UNKNOWN REASON=no_jq"
  exit 0
}

# Newer agy (Windows 1.5.x) has a `usage` subcommand; older builds took the /usage slash command.
# Fall back only when the subcommand fails or is not an agy JSON reply (an old agy's help text).
# MSYS_NO_PATHCONV keeps Git Bash from turning "/usage" into C:/Program Files/Git/usage, which
# agy then answers as a prompt (a real model call, ~20k tokens) instead of the slash command.
out=$("$AGY" usage --json 2>&1)
rc=$?
if [ "$rc" -ne 0 ] || ! "$JQ" -e 'type == "object" and has("status")' <<<"$out" >/dev/null 2>&1; then
  out=$(MSYS_NO_PATHCONV=1 "$AGY" --print "/usage" --output-format json 2>&1)
  rc=$?
fi
if [ "$rc" -ne 0 ]; then
  if printf '%s\n' "$out" | grep -qi 'sign in'; then
    echo "Gemini usage unavailable (not signed in)."
    echo "STATUS=UNKNOWN REASON=not_signed_in"
  else
    echo "Gemini usage unavailable (agy exit $rc)."
    echo "STATUS=UNKNOWN REASON=agy_failed"
  fi
  exit 0
fi

if [ -z "$out" ]; then
  echo "Gemini usage unavailable (empty output)."
  echo "STATUS=UNKNOWN REASON=empty_output"
  exit 0
fi

unreadable() {
  echo "Gemini usage output unreadable."
  echo "STATUS=UNKNOWN REASON=unreadable_usage"
  exit 0
}

"$JQ" -e '.status == "SUCCESS"' <<<"$out" >/dev/null 2>&1 || unreadable
b5h=$("$JQ" -c '[.command.data.groups[]?.buckets[]? | select(.window == "5h")][0] // empty' <<<"$out" 2>/dev/null)
bwk=$("$JQ" -c '[.command.data.groups[]?.buckets[]? | select(.window == "weekly")][0] // empty' <<<"$out" 2>/dev/null)
# Some tiers (seen on Windows, 2026-12-05) have only a weekly bucket: then there is no 5h limit.
if [ -n "$b5h" ]; then
  "$JQ" -e '(.remaining_fraction|type=="number") and (.reset_time|type=="string")' <<<"$b5h" >/dev/null 2>&1 || unreadable
fi
"$JQ" -e '(.remaining_fraction|type=="number") and (.reset_time|type=="string")' <<<"${bwk:-null}" >/dev/null 2>&1 || unreadable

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
  isnum "$u" || unreadable
  isnum "$r" || unreadable
  if [ "$r" -gt 0 ] && [ "$NOW" -ge "$r" ]; then
    u=0
    r=$(( r + w * 60 ))
  fi
  U=$u
  R=$r
  E=$(( w > 0 ? (100 - (R - NOW) * 100 / (w * 60)) : 0 ))
  [ "$E" -lt 0 ] && E=0
}

if [ -n "$b5h" ]; then win "$b5h" 300; PU=$U; PR=$R; else PU=0; PR=$NOW; fi
win "$bwk" 10080; WU=$U; WR=$R; WE=$E

echo "Gemini usage (live)"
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
