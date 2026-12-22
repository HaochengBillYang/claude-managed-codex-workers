#!/bin/bash
# Reads Codex usage and banked resets from the same read-only app-server response
# (account/rateLimits/read). Each cache is written atomically and independently.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/portable.sh"   # Windows: jq shim (no-op elsewhere)
source "$(dirname "$0")/usage-cache.sh"
OUT=${CODEX_RESETS_FILE:-$HOME/.claude/codex-resets.json}
LIMITS=${CODEX_LIMITS_FILE:-$HOME/.claude/codex-limits.json}
APP_CODEX=/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex
WIN_CODEX=
if [ -n "${LOCALAPPDATA:-}" ]; then   # Windows Codex app: CLI under a per-version hash directory
  WIN_CODEX=$(ls -t "$LOCALAPPDATA"/OpenAI/Codex/bin/*/codex.exe 2>/dev/null | head -1)
fi
if [ -n "${CODEX_BIN:-}" ]; then CODEX=$CODEX_BIN
elif [ -x "$APP_CODEX" ]; then CODEX=$APP_CODEX
elif [ -n "$WIN_CODEX" ]; then CODEX=$WIN_CODEX
else CODEX=$(command -v codex || echo codex)
fi

usage_lock "$OUT"
rc=$?
[ "$rc" -eq 1 ] && exit 0
[ "$rc" -eq 0 ] || exit 1
trap usage_unlock EXIT
trap 'exit 1' HUP INT TERM

now=$(date +%s)
if [ "${1:-}" = --background ]; then
  # Recheck after acquiring the lock, in case another session just finished.
  usage_attempt_recent "$OUT" "$now" && exit 0
  cached=$(codex_limits_cache "$LIMITS") || cached=
  lupd=$(jq -r '.updated // 0' <<<"$cached")
  rupd=$(codex_resets_updated "$OUT")
  if [ "$(( now - ${lupd:-0} ))" -lt 300 ] && [ "$(( now - rupd ))" -lt 300 ]; then exit 0; fi
fi
usage_write "$OUT.attempt" "$now" || exit 1

summary=$({
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-usage","version":"1"}}}'
  sleep 1
  printf '%s\n' '{"jsonrpc":"2.0","method":"initialized"}'
  printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}'
  sleep "${CODEX_RESETS_WAIT:-6}"
} | usage_limited "${CODEX_USAGE_TIMEOUT:-60}" "$CODEX" app-server 2>/dev/null | jq -nRc '
  first(inputs | fromjson? | objects | select(.id == 2)) | .result // empty
' 2>/dev/null)

[ -n "$summary" ] || exit 1
now=$(date +%s)
written=1
resets=$(jq -ce --argjson now "$now" '
  .rateLimitResetCredits | select(type == "object" and
    (.availableCount | type == "number" and . >= 0 and floor == .) and
    (.credits == null or (.credits | type == "array")))
  | {available: .availableCount,
     credits: [(.credits // [])[] | select(.status=="available") | {title, expiresAt, status}],
     updated: $now, source: "app-server"}
  | select(all(.credits[]; .expiresAt == null or (.expiresAt | type == "number")))
  | .expires = ([.credits[].expiresAt | select(. != null)] | min
                | if . == null then null else strflocaltime("%Y-%m-%d") end)
' <<<"$summary" 2>/dev/null) && usage_write "$OUT" "$resets" && written=0

limits=$(jq -ce --argjson now "$now" '
  def window: if type == "object" then
    {used_percent: .usedPercent, resets_at: .resetsAt, window_minutes: .windowDurationMins}
    else null end;
  .rateLimits | select(type == "object")
  | {limit_id: .limitId, limit_name: .limitName, normal_model_slug: .normalModelSlug,
     primary: (.primary | window), secondary: (.secondary | window),
     credits: (.credits | if type == "object" then
       {has_credits: .hasCredits, unlimited, balance} else null end),
     individual_limit: .individualLimit, spend_control_reached: .spendControlReached,
     plan_type: .planType, rate_limit_reached_type: .rateLimitReachedType,
     updated: $now, source: "app-server"}
  | '"$CODEX_VALID_LIMITS" <<<"$summary" 2>/dev/null) && usage_write "$LIMITS" "$limits" && written=0
exit "$written"
