#!/bin/bash
# Prints Gemini (agy) rate-limit status from `agy --print "/usage" --output-format json`.
# Last line is machine-readable: STATUS=OK|THROTTLE|SQUEEZE|BLOCKED|UNKNOWN [UNTIL=..] [REASON=..]
set -u

LOCAL_AGY="$HOME/.local/bin/agy"
if [ -n "${AGY_BIN:-}" ]; then AGY=$AGY_BIN
elif [ -x "$LOCAL_AGY" ]; then AGY=$LOCAL_AGY
else AGY=$(command -v agy || echo agy)
fi
JQ=$(command -v jq) || JQ=/usr/bin/jq
NOW=$(date +%s)

# no-browser/open: agy must never open a login tab from a background poll.
NO_BROWSER=$(cd "$(dirname "$0")" && pwd)/no-browser
out=$(PATH="$NO_BROWSER:$PATH" "$AGY" --print "/usage" --output-format json 2>&1 </dev/null)
rc=$?
if [ "$rc" -ne 0 ]; then
  if printf '%s\n' "$out" | grep -qiE 'sign in|log in|authentication (required|failed|interrupted)'; then
    echo "Gemini usage unavailable (not signed in, or offline)."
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
"$JQ" -e '(.remaining_fraction|type=="number") and (.reset_time|type=="string")' <<<"${b5h:-null}" >/dev/null 2>&1 || unreadable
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

win "$b5h" 300;   PU=$U; PR=$R
win "$bwk" 10080; WU=$U; WR=$R; WE=$E

echo "Gemini usage (live)"
echo "  5-hour window: ${PU}% used, resets $(fmt "$PR")"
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
