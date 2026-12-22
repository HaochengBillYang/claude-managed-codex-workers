#!/bin/bash
# Usage: codex-run.sh <low|medium|high> <read-only|workspace-write> <workdir> <brief-file> (model: $CODEX_MODEL, default gpt-6.3-astra)
set -u
. "$(dirname "${BASH_SOURCE[0]}")/usage-cache.sh"

# Works on macOS and on Windows under Git Bash (MSYS).
APP_CODEX=/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex
# Windows: the Codex app unpacks its CLI under a per-version hash directory.
WIN_CODEX=
if [ -n "${LOCALAPPDATA:-}" ]; then
  WIN_CODEX=$(ls -t "$LOCALAPPDATA"/OpenAI/Codex/bin/*/codex.exe 2>/dev/null | head -1)
fi
if [ -n "${CODEX_BIN:-}" ]; then CODEX=$CODEX_BIN
elif [ -x "$APP_CODEX" ]; then CODEX=$APP_CODEX
elif [ -n "$WIN_CODEX" ]; then CODEX=$WIN_CODEX
else CODEX=$(command -v codex || echo codex)
fi
JQ=$(command -v jq || true)
if [ -z "$JQ" ] && [ -n "${LOCALAPPDATA:-}" ]; then   # winget install jqlang.jq (its Links alias is invisible to MSYS)
  JQ=$(ls "$LOCALAPPDATA"/Microsoft/WinGet/Packages/jqlang.jq_*/jq.exe 2>/dev/null | head -1)
fi
JQ=${JQ:-/usr/bin/jq}
if [ ! -x "$JQ" ]; then
  echo 'codex-run: jq not found (winget install jqlang.jq / brew install jq)' >&2
  exit 2
fi
RUNS_DIR=${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}
BATCH=${CODEX_BATCH:-adhoc}
EFFORT=$1
SB=$2
DIR=$3
BRIEF=$4
SBARGS=(-s "$SB")

brief_path=$BRIEF
workdir_path=$DIR
codex_workdir=$DIR
codex_result=$BRIEF.result
case $brief_path in /*|[A-Za-z]:[/\\]*) ;; *) brief_path=$PWD/$brief_path;; esac
case $workdir_path in /*|[A-Za-z]:[/\\]*) ;; *) workdir_path=$PWD/$workdir_path;; esac
# On Windows, record native paths (C:/...) so non-MSYS readers such as the plugin can open them.
if command -v cygpath >/dev/null 2>&1; then
  brief_path=$(cygpath -m -- "$brief_path")
  workdir_path=$(cygpath -m -- "$workdir_path")
  codex_workdir=$(cygpath -m -- "$DIR")
  codex_result=$(cygpath -m -- "$BRIEF.result")
fi
name=${BRIEF##*/}
name=${name%.md}

mkdir -p -- "$RUNS_DIR" || exit 1
# Derive the ID and epoch timestamp from the same clock reading.
timestamp=$(date '+%Y%m%d-%H%M%S %s') || exit 1
id=${timestamp% *}-$$
started_at=${timestamp##* }
record=$RUNS_DIR/$id.json

write_record() {
  MSYS2_ARG_CONV_EXCL='*' "$JQ" -n \
    --arg id "$id" --arg name "$name" --arg batch "$BATCH" \
    --arg brief "$brief_path" --arg workdir "$workdir_path" \
    --arg effort "$EFFORT" --arg model "${CODEX_MODEL:-gpt-6.3-astra}" \
    --arg sandbox "$SB" --argjson pid "$child_pid" \
    --arg status "$1" --argjson exit_code "$2" \
    --argjson started_at "$started_at" --argjson ended_at "$3" \
    --arg failure "${FAILURE:-}" \
    '{
      $id, $name, $batch, $brief, $workdir, $effort, $model, $sandbox, $pid,
      $status, $exit_code, $started_at, $ended_at,
      failure: (if $failure == "" then null else $failure end),
      events: ($brief + ".events.jsonl"),
      result: ($brief + ".result"),
      log: ($brief + ".log")
    }' > "$record.tmp" && usage_replace "$record.tmp" "$record" || {
      printf 'codex-run: failed to write run record %s\n' "$record" >&2
      return 1
    }
}

write_final_record() {
  local ended_at
  if ! ended_at=$(date +%s) || ! write_record "$1" "$2" "$ended_at"; then
    printf 'codex-run: failed to write final record %s (status %s)\n' "$record" "$1" >&2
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
    pid=${pid%$'\r'}   # jq.exe (Windows) ends lines with CRLF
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

"$CODEX" exec --json -m "${CODEX_MODEL:-gpt-6.3-astra}" -c "model_reasoning_effort=\"$EFFORT\"" "${SBARGS[@]}" \
  --skip-git-repo-check -C "$codex_workdir" -o "$codex_result" - \
  < "$BRIEF" > "$BRIEF.events.jsonl" 2> "$BRIEF.log" &
child_pid=$!
if [[ -n $interrupted ]]; then
  finish_killed
fi
write_record running null null
prune_records

# Watchdog: a worker whose event stream stays silent for CODEX_IDLE_TIMEOUT seconds (default
# 20 min of *awake* time) is stopped and recorded as `stalled`; time asleep is not counted. Otherwise
# a hung worker would hold a THROTTLE/SQUEEZE slot forever.
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
IDLE=${CODEX_IDLE_TIMEOUT:-1200}
rm -f -- "$BRIEF.stalled"
(
  # Count only *awake* silence: each check adds at most two intervals, so time the Mac
  # spent asleep (one huge gap between checks) does not make the worker look stalled on wake.
  interval=${CODEX_WATCHDOG_INTERVAL:-30}
  prev_check=$(date +%s); prev_mtime=$(mtime "$BRIEF.events.jsonl"); silent=0
  while kill -0 "$child_pid" 2>/dev/null; do
    sleep "$interval"
    now=$(date +%s); cur_mtime=$(mtime "$BRIEF.events.jsonl")
    if [ "$cur_mtime" != "$prev_mtime" ]; then
      silent=0
    else
      step=$(( now - prev_check )); cap=$(( interval * 2 ))
      [ "$step" -gt "$cap" ] && step=$cap
      silent=$(( silent + step ))
    fi
    prev_check=$now; prev_mtime=$cur_mtime
    if [ "$silent" -gt "$IDLE" ]; then
      : > "$BRIEF.stalled"; kill -TERM "$child_pid" 2>/dev/null; break
    fi
  done
) &
watchdog_pid=$!

wait "$child_pid"
rc=$?
kill "$watchdog_pid" 2>/dev/null; wait "$watchdog_pid" 2>/dev/null
status=failed
FAILURE=
if (( rc == 0 )); then
  status=done
elif [ -f "$BRIEF.stalled" ]; then
  FAILURE=stalled
  rm -f -- "$BRIEF.stalled"
# Classify limits only from Codex's own stderr and its error/turn.failed events: never from
# item output, which may quote any text (a worker reading a file that says "quota" is not a limit).
elif { cat "$BRIEF.log" 2>/dev/null
       "$JQ" -c 'select(.type == "error" or .type == "turn.failed")' "$BRIEF.events.jsonl" 2>/dev/null
     } | grep -qiE "usage limit|rate.?limit.?(reached|exceeded)|rate_limit_reached|quota|\b429\b"; then
  FAILURE=rate_limit   # Codex hit its limit mid-run: a candidate for the Claude fallback
else
  FAILURE=error
fi
write_final_record "$status" "$rc"
prune_records

echo "codex exit=$rc  result=$BRIEF.result  log=$BRIEF.log"
grep -iE 'rate.?limit|usage limit|quota' "$BRIEF.log" | tail -3
"$(dirname "$0")/codex-usage.sh"
exit "$rc"
