#!/bin/bash
# Prints Codex rate-limit status from the newer of the live cache and session logs.
# Last line is machine-readable: STATUS=OK|THROTTLE|SQUEEZE|BLOCKED|UNKNOWN [UNTIL=..] [RESETS=n] [ADVICE=..] [REASON=..]
# Portable across macOS (BSD date/stat) and Windows Git Bash / Linux (GNU date/stat).
set -u
unknown() {
  printf '%s\n' "$1" 'STATUS=UNKNOWN'
  exit 0
}
JQ_BIN=$(command -v jq || true)
if [ -z "$JQ_BIN" ] && [ -n "${LOCALAPPDATA:-}" ]; then   # winget install jqlang.jq (its Links alias is invisible to MSYS)
  JQ_BIN=$(ls "$LOCALAPPDATA"/Microsoft/WinGet/Packages/jqlang.jq_*/jq.exe 2>/dev/null | head -1)
fi
JQ_BIN=${JQ_BIN:-/usr/bin/jq}
[ -x "$JQ_BIN" ] || unknown 'jq not found (winget install jqlang.jq / brew install jq)'
# jq.exe on Windows emits CRLF; strip it but keep jq's own exit status (fail-closed checks rely on it).
jq() { "$JQ_BIN" "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; }
epoch_fmt() { date -d "@$1" "$2" 2>/dev/null || date -r "$1" "$2"; }   # epoch, format
day_end_epoch() { date -d "$1 23:59:59" +%s 2>/dev/null || date -j -f "%Y-%m-%d %H:%M:%S" "$1 23:59:59" +%s 2>/dev/null || echo 0; }
script_dir=$(dirname "$0")
source "$script_dir/usage-cache.sh"
NOW=$(date +%s)
LIMITS_FILE=${CODEX_LIMITS_FILE:-$HOME/.claude/codex-limits.json}
RESETS_FILE=${CODEX_RESETS_FILE:-$HOME/.claude/codex-resets.json}
REFRESH=$script_dir/codex-resets-refresh.sh

cached=$(codex_limits_cache "$LIMITS_FILE") || cached=
lupd=0
[ -n "$cached" ] && lupd=$(jq -r '.updated' <<<"$cached")
rupd=$(codex_resets_updated "$RESETS_FILE")
# Start before any UNKNOWN exit. The refresher checks the attempt gap again under its lock.
if [ -x "$REFRESH" ] && { [ "$(( NOW - lupd ))" -ge 300 ] || [ "$(( NOW - rupd ))" -ge 300 ]; } \
  && ! usage_attempt_recent "$RESETS_FILE" "$NOW"; then
  usage_detach "$REFRESH" --background >/dev/null 2>&1
fi

# Newest *valid* snapshot across the newest 40 uncompressed session files. Skip
# partial JSON lines and premium entries with null windows, including refused runs.
valid_rl() {
  grep '"rate_limits"' "$1" 2>/dev/null | tail -20 | jq -Rc '
    fromjson? | .. | objects | select(has("rate_limits")) | .rate_limits | '"$CODEX_VALID_LIMITS" 2>/dev/null | tail -1
}
session_files() {
  local dir=$HOME/.codex/sessions
  if stat -c %Y "$dir" >/dev/null 2>&1; then
    find "$dir" -name '*.jsonl' -type f -exec stat -c '%Y %n' {} + 2>/dev/null
  else
    find "$dir" -name '*.jsonl' -type f -exec stat -f '%m %N' {} + 2>/dev/null
  fi
}
f=""; rl=""; seen=""; snap=0
while IFS= read -r entry; do
  c=${entry#* }
  grep -q '"rate_limits"' "$c" || continue
  seen=$c
  rl=$(valid_rl "$c")
  if [ -n "$rl" ]; then f=$c; snap=${entry%% *}; break; fi
done < <(session_files | sort -nr | head -40)
if [ -n "$cached" ] && { [ -z "$rl" ] || [ "$lupd" -gt "$snap" ]; }; then
  rl=$cached; snap=$lupd; f=$LIMITS_FILE
fi
unreadable() { echo "Codex usage snapshot unreadable ($f)."; echo "STATUS=UNKNOWN REASON=unreadable_snapshot"; exit 0; }
if [ -z "$rl" ]; then
  [ -n "$seen" ] && { f=$seen; unreadable; }
  echo "No Codex usage snapshot found (run any codex task first)."
  echo "STATUS=UNKNOWN"
  exit 0
fi
age=$(( (NOW - snap) / 60 ))
fmt() { epoch_fmt "$1" '+%a %b %d %H:%M'; }
win() { # name json -> sets U (effective used %), R (reset epoch), E (elapsed % of window)
  local u r w; u=$(jq -r ".$1.used_percent // 0" <<<"$rl"); r=$(jq -r ".$1.resets_at // 0" <<<"$rl"); w=$(jq -r ".$1.window_minutes // 0" <<<"$rl")
  if [ "$r" -gt 0 ] && [ "$NOW" -ge "$r" ]; then u=0; r=$(( r + w*60 )); fi   # window already reset since snapshot
  U=${u%.*}; R=$r
  E=$(( w>0 ? (100 - (R-NOW)*100/(w*60)) : 0 )); [ $E -lt 0 ] && E=0
}
isnum() { case ${1:-} in ''|*[!0-9]*) return 1;; esac; }
win primary;   PU=$U; PR=$R
win secondary; WU=$U; WR=$R; WE=$E
for v in "$PU" "$PR" "$WU" "$WR" "$WE"; do isnum "$v" || unreadable; done
echo "Codex usage (snapshot ${age} min old)"
echo "  5-hour window: ${PU}% used, resets $(fmt $PR)"
echo "  Weekly window: ${WU}% used (${WE}% of week elapsed), resets $(fmt $WR)"
RN=0; REXP=0
if [ -f "$RESETS_FILE" ]; then
  RN=$(jq -ser "select(length == 1) | .[0].available | select(type == \"number\" and . >= 0 and floor == .)" "$RESETS_FILE" 2>/dev/null) || RN=0
  case $RN in ''|*[!0-9]*) RN=0;; esac
  rx=$(jq -sr "select(length == 1) | .[0].expires // empty" "$RESETS_FILE" 2>/dev/null)
  [ -n "$rx" ] && REXP=$(day_end_epoch "$rx")
  if [ "$REXP" -gt 0 ] && [ "$NOW" -gt "$REXP" ]; then RN=0; fi   # expired
fi
if [ "$RN" -gt 0 ]; then
  echo "  Banked resets: $RN$( [ "$REXP" -gt 0 ] && echo " (expire $(epoch_fmt $REXP '+%a %b %d'))" ) - restore 5h + weekly; user redeems via Codex Usage settings or /usage"
fi
credits=$(jq -r 'if .credits.unlimited then "unlimited" elif .credits.has_credits then (.credits.balance|tostring) else empty end' <<<"$rl" 2>/dev/null)
[ -n "$credits" ] && echo "  Credits: $credits"

ahead=$(( WU - WE ))
EXTRA=""; [ "$RN" -gt 0 ] && EXTRA=" RESETS=$RN"
soon=0; [ "$RN" -gt 0 ] && [ "$REXP" -gt 0 ] && [ $(( REXP - NOW )) -lt 259200 ] && soon=1
SQUEEZE_MAX=${CODEX_SQUEEZE_MAX:-97}
reached=$(jq -r ".rate_limit_reached_type // empty" <<<"$rl" 2>/dev/null)
adv5=""; if [ "$RN" -gt 0 ]; then [ $WU -ge 50 ] && adv5=" ADVICE=REDEEM_RECOMMENDED" || adv5=" ADVICE=REDEEM_OPTIONAL"; fi
if [ $PU -ge $SQUEEZE_MAX ] || { [ -n "$reached" ] && [ $PU -ge 90 ]; }; then
  echo "STATUS=BLOCKED UNTIL=$PR$EXTRA$adv5 REASON=5h_limit"
elif [ $PU -ge 90 ] && [ $WU -lt 95 ]; then
  # SQUEEZE: use the tail of the 5h window for backlog work only (priority < 0, low effort, one at a time).
  echo "STATUS=SQUEEZE UNTIL=$PR$EXTRA$adv5 REASON=5h=${PU}%"
elif [ $WU -ge 95 ]; then
  adv=""; [ "$RN" -gt 0 ] && adv=" ADVICE=REDEEM_RECOMMENDED"
  echo "STATUS=BLOCKED UNTIL=$WR$EXTRA$adv REASON=weekly_limit"
else
  adv=""; [ $soon -eq 1 ] && { [ $PU -gt 20 ] || [ $WU -gt 20 ]; } && adv=" ADVICE=REDEEM_BEFORE_EXPIRY"
  # Banked resets enlarge the effective weekly budget, so pace alone does not throttle while any remain.
  if [ $PU -ge 70 ] || { [ "$RN" -eq 0 ] && [ $ahead -gt 15 ]; }; then
    echo "STATUS=THROTTLE$EXTRA$adv REASON=5h=${PU}%,weekly_ahead_of_pace_by=${ahead}pts"
  else echo "STATUS=OK$EXTRA$adv"; fi
fi
