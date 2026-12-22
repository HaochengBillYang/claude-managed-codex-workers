#!/bin/bash
# Usage: gemini-run.sh <low|medium|high|xhigh> <read-only|workspace-write> <workdir> <brief-file> (model: $GEMINI_MODEL, default gemini-4-hydrogen-<effort>)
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
. "$(dirname "${BASH_SOURCE[0]}")/usage-cache.sh"
JQ=$(command -v jq) || JQ=/usr/bin/jq
RUNS_DIR=${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}
BATCH=${CODEX_BATCH:-adhoc}
EFFORT=$1
SB=$2
DIR=$3
BRIEF=$4
MODEL=${GEMINI_MODEL:-gemini-4-hydrogen-$EFFORT}

MODE_ARGS=()
if [ "$SB" = "workspace-write" ]; then
  MODE_ARGS=(--mode accept-edits)
fi

brief_path=$BRIEF
workdir_path=$DIR
case $brief_path in /*|[A-Za-z]:[/\\]*) ;; *) brief_path=$PWD/$brief_path;; esac
case $workdir_path in /*|[A-Za-z]:[/\\]*) ;; *) workdir_path=$PWD/$workdir_path;; esac
name=${BRIEF##*/}
name=${name%.md}

prompt=$(cat -- "$BRIEF") || exit 1
# Windows caps a command line at ~32k chars: pass a long brief by file path instead of inline.
if [ ${#prompt} -gt 20000 ]; then
  bp=$brief_path; command -v cygpath >/dev/null 2>&1 && bp=$(cygpath -m -- "$brief_path")
  prompt="Read the file $bp in full and follow it exactly as your task brief."
fi
mkdir -p -- "$RUNS_DIR" || exit 1
# Derive the ID and epoch timestamp from the same clock reading.
timestamp=$(date '+%Y%m%d-%H%M%S %s') || exit 1
id=${timestamp% *}-${GEMINI_RUN_ID_PID:-$$}   # the gemini-run.sh wrapper passes its own pid
started_at=${timestamp##* }
record=$RUNS_DIR/$id.json

# Tokens this run used, from agy's own counts: the result event's usage, or, for a run that never
# finished (killed, stalled), the sum of its completed steps' usage. null until any step reports.
# Account-level usage (gemini-usage.sh) is a rounded share of the window, too coarse to see one run.
run_tokens() {
  { tr -d '\r' < "$brief_path.events.jsonl"; } 2>/dev/null | "$JQ" -cRn '
    [inputs | fromjson? | objects] as $ev
    | ([$ev[] | select(.event == "result") | .result.usage | objects | select(length > 0)] | last)
      // ([$ev[] | select(.event == "step_update" and .step_update.state == "DONE")
          | .step_update.usage | objects | select(length > 0)]
         | if length == 0 then null
           else reduce .[] as $u ({}; reduce ($u | keys_unsorted[]) as $k (.; .[$k] += ($u[$k] // 0)))
           end)' 2>/dev/null || echo null
}

write_record() {
  local tokens=null
  [ "$1" = running ] || tokens=$(run_tokens)
  [ -n "$tokens" ] || tokens=null
  "$JQ" -n --argjson tokens "$tokens" \
    --arg id "$id" --arg name "$name" --arg batch "$BATCH" \
    --arg brief "$brief_path" --arg workdir "$workdir_path" \
    --arg effort "$EFFORT" --arg engine "gemini" --arg model "$MODEL" \
    --arg sandbox "$SB" --argjson pid "$child_pid" \
    --arg status "$1" --argjson exit_code "$2" \
    --argjson started_at "$started_at" --argjson ended_at "$3" \
    --arg failure "${FAILURE:-}" \
    '{
      $id, $name, $batch, $brief, $workdir, $effort, $engine, $model, $sandbox, $pid,
      $status, $exit_code, $started_at, $ended_at,
      failure: (if $failure == "" then null else $failure end),
      $tokens,
      events: ($brief + ".events.jsonl"),
      result: ($brief + ".result"),
      log: ($brief + ".log")
    }' > "$record.tmp" && usage_replace "$record.tmp" "$record"
}

write_final_record() {
  local ended_at
  if ! ended_at=$(date +%s) || ! write_record "$1" "$2" "$ended_at"; then
    printf 'gemini-run: failed to write final record %s (status %s)\n' "$record" "$1" >&2
    exit 1
  fi
}

prune_records() (
  LC_ALL=C
  shopt -s nullglob
  # IDs sort by start time, so finalizing a record does not change its rank.
  records=("$RUNS_DIR"/*.json)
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

child_pid=
watchdog_pid=
interrupted=
finish_killed() {
  trap '' INT TERM HUP
  local deadline=$((SECONDS + 10))
  if [[ -n $watchdog_pid ]]; then
    kill "$watchdog_pid" 2>/dev/null
  fi
  kill -TERM "$child_pid" 2>/dev/null
  while kill -0 "$child_pid" 2>/dev/null && (( SECONDS < deadline )); do
    sleep 0.1
  done
  if kill -0 "$child_pid" 2>/dev/null; then
    kill -KILL "$child_pid" 2>/dev/null
  fi
  wait "$child_pid" 2>/dev/null
  write_final_record killed 130
  prune_records
  exit 130
}
on_signal() {
  interrupted=yes
  if [[ -n $child_pid ]]; then
    finish_killed
  fi
}
trap on_signal INT TERM HUP

# cd -P: agy compares resolved write targets with the workspace path, so the workspace must be physical (macOS /var -> /private/var).
# no-browser/open: a failed token refresh must fail the run, never open a login tab.
NO_BROWSER=$(cd "$(dirname "$0")" && pwd)/no-browser
(cd -P "$DIR" && PATH="$NO_BROWSER:$PATH" && exec "$AGY" --print "$prompt" --model "$MODEL" --sandbox \
  --settings '{"permissions":{"allow":["command(*)"]}}' \
  --output-format stream-json --print-timeout 0 \
  ${MODE_ARGS[@]+"${MODE_ARGS[@]}"}) \
  > "$brief_path.events.jsonl" 2> "$brief_path.log" &
child_pid=$!
if [[ -n $interrupted ]]; then
  finish_killed
fi
write_record running null null
prune_records

# Watchdog: a worker whose event stream stays silent for CODEX_IDLE_TIMEOUT seconds (default
# 20 min) is stopped and recorded as `stalled`, e.g. after the Mac slept mid-run. Otherwise
# a hung worker would hold a THROTTLE/SQUEEZE slot forever.
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
IDLE=${GEMINI_IDLE_TIMEOUT:-${CODEX_IDLE_TIMEOUT:-300}}   # Gemini: 5 min (agy can hang after finishing)
rm -f -- "$brief_path.stalled"
(
  # Count only *awake* silence: each check adds at most two intervals, so time the Mac
  # spent asleep (one huge gap between checks) does not make the worker look stalled on wake.
  interval=${CODEX_WATCHDOG_INTERVAL:-30}
  prev_check=$(date +%s); prev_mtime=$(mtime "$brief_path.events.jsonl"); silent=0
  while kill -0 "$child_pid" 2>/dev/null; do
    sleep "$interval"
    now=$(date +%s); cur_mtime=$(mtime "$brief_path.events.jsonl")
    if [ "$cur_mtime" != "$prev_mtime" ]; then
      silent=0
    else
      step=$(( now - prev_check )); cap=$(( interval * 2 ))
      [ "$step" -gt "$cap" ] && step=$cap
      silent=$(( silent + step ))
    fi
    prev_check=$now; prev_mtime=$cur_mtime
    if [ "$silent" -gt "$IDLE" ]; then
      : > "$brief_path.stalled"; kill -TERM "$child_pid" 2>/dev/null; break
    fi
  done
) &
watchdog_pid=$!

wait "$child_pid"
rc=$?
kill "$watchdog_pid" 2>/dev/null; wait "$watchdog_pid" 2>/dev/null

result_json=$(grep '"result"' "$brief_path.events.jsonl" 2>/dev/null \
  | "$JQ" -c 'select(.event == "result") | .result' 2>/dev/null | tail -1)
if [ -n "$result_json" ]; then
  "$JQ" -j '.response // empty' <<<"$result_json" > "$brief_path.result"
fi

status=failed
FAILURE=
if [ -f "$brief_path.stalled" ]; then
  FAILURE=stalled
  rm -f -- "$brief_path.stalled"
elif [ "$rc" -eq 0 ] && [ -n "$result_json" ] && \
     "$JQ" -e '.status == "SUCCESS"' <<<"$result_json" >/dev/null 2>&1; then
  if "$JQ" -e '(.denied_actions // []) | length > 0' <<<"$result_json" >/dev/null 2>&1; then
    FAILURE=denied
  else
    status=done
  fi
# Classify limits only from agy's stderr and its result event: never from agent_response deltas
# or tool output, which may quote arbitrary text.
elif { cat "$brief_path.log" 2>/dev/null
       "$JQ" -c 'del(.response)' <<<"$result_json" 2>/dev/null   # never the model's own answer text
     } | grep -qiE "usage limit|rate.?limit|rate_limit_reached|quota|\b429\b"; then
  FAILURE=rate_limit
else
  FAILURE=error
fi
write_final_record "$status" "$rc"
prune_records

echo "gemini exit=$rc  tokens=$(run_tokens | "$JQ" -r '.total_tokens // "?"' 2>/dev/null | tr -d '\r')  result=$BRIEF.result  log=$BRIEF.log"
grep -iE 'rate.?limit|usage limit|quota' "$brief_path.log" | tail -3
"$(dirname "$0")/gemini-usage.sh" --live
# A failed run must fail the exit code even when agy itself exited 0 (e.g. denied actions).
if [ "$status" = done ]; then exit 0; fi
[ "$rc" -ne 0 ] && exit "$rc"
exit 1
