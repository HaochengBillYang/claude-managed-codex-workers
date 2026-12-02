#!/bin/bash
# Usage: handoff-brief.sh <run-record.json>
# Builds a continuation brief on stdout from a run record, its events log, and the workdir.
# bash 3.2 compatible; works with BSD and GNU tools.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/portable.sh"   # Windows: jq shim (no-op elsewhere)

if [ $# -lt 1 ] || [ -z "${1:-}" ]; then
  printf 'Usage: handoff-brief.sh <run-record.json>\n' >&2
  exit 1
fi

RECORD=$1
if [ ! -f "$RECORD" ] || [ ! -r "$RECORD" ]; then
  printf 'handoff-brief: cannot read run record: %s\n' "$RECORD" >&2
  exit 1
fi

JQ=$(command -v jq 2>/dev/null || echo /usr/bin/jq)
if [ ! -x "$JQ" ] && [ "$(type -t "$JQ")" != function ]; then
  printf 'handoff-brief: jq not found\n' >&2
  exit 1
fi

if ! "$JQ" -e 'type == "object"' "$RECORD" >/dev/null 2>&1; then
  printf 'handoff-brief: invalid run record JSON: %s\n' "$RECORD" >&2
  exit 1
fi

{
  IFS= read -r engine
  IFS= read -r model
  IFS= read -r brief
  IFS= read -r workdir
  IFS= read -r started_at
  IFS= read -r ended_at
  IFS= read -r events
} < <("$JQ" -r '
  (.engine // "codex" | if . == "" then "codex" else . end),
  (.model // "unknown" | if . == "" then "unknown" else . end),
  (.brief // ""),
  (.workdir // ""),
  (.started_at // 0),
  (.ended_at // 0),
  (.events // "")
' "$RECORD")

if [ -z "$brief" ] || [ ! -f "$brief" ] || [ ! -r "$brief" ]; then
  printf 'handoff-brief: missing or unreadable brief: %s\n' "${brief:-<unset>}" >&2
  exit 1
fi

case $started_at in ''|*[!0-9]*) started_at=0;; esac
case $ended_at   in ''|*[!0-9]*) ended_at=0;; esac
if [ "$ended_at" -gt "$started_at" ] && [ "$started_at" -gt 0 ]; then
  minutes=$(( (ended_at - started_at) / 60 ))
else
  minutes=0
fi

print_codex_progress() {
  local evt=$1 msgs cmds
  msgs=$("$JQ" -R -s -r '
    [
      split("\n")[]
      | fromjson? // empty
      | select(.type == "item.completed" and .item.type == "agent_message")
      | (.item.text // "")
      | gsub("[\\r\\n]+"; " ")
      | select(length > 0)
      | .[0:300]
    ]
    | .[-8:][]
    | "- " + .
  ' "$evt" 2>/dev/null)

  cmds=$("$JQ" -R -s -r '
    [
      split("\n")[]
      | fromjson? // empty
      | select(.type == "item.completed" and .item.type == "command_execution")
      | (.item.command // "")
      | sub("^/bin/(z|ba)sh -lc "; "")
      | gsub("[\\r\\n]+"; " ")
      | select(length > 0)
    ]
    | .[-15:][]
    | "- `" + . + "`"
  ' "$evt" 2>/dev/null)

  printf '### Recent messages\n'
  if [ -n "$msgs" ]; then printf '%s\n' "$msgs"; else printf '(none)\n'; fi
  printf '\n### Recent commands\n'
  if [ -n "$cmds" ]; then printf '%s\n' "$cmds"; else printf '(none)\n'; fi
}

print_gemini_progress() {
  local evt=$1 msgs tools
  msgs=$("$JQ" -R -s -r '
    [
      split("\n")[]
      | fromjson? // empty
      | select(.event == "step_update" and .step_update.step_type == "agent_response")
    ]
    | group_by(.step_update.step_index)
    | map(
        map(.step_update.text_delta // "")
        | add
        | gsub("[\\r\\n]+"; " ")
        | select(length > 0)
        | .[0:300]
      )
    | .[-8:][]
    | "- " + .
  ' "$evt" 2>/dev/null)

  tools=$("$JQ" -R -s -r '
    [
      split("\n")[]
      | fromjson? // empty
      | select(.event == "step_update" and .step_update.step_type == "tool" and (.step_update.state == "ACTIVE" or .step_update.state == null))
      | .step_update
      | (.tool_name // "unknown") as $name
      | ((.tool_info.parameters // {}) | to_entries | map("\(.key)=\(.value | tostring | .[0:80])") | join(", ")) as $params
      | if $params == "" then $name else "\($name) (\($params))" end
    ]
    | .[-15:][]
    | "- " + .
  ' "$evt" 2>/dev/null)

  printf '### Recent messages\n'
  if [ -n "$msgs" ]; then printf '%s\n' "$msgs"; else printf '(none)\n'; fi
  printf '\n### Recent tools\n'
  if [ -n "$tools" ]; then printf '%s\n' "$tools"; else printf '(none)\n'; fi
}

find_modified_files() {
  local dir=$1 since=$2 ref ts
  if [ "$since" -le 0 ] 2>/dev/null; then
    find "$dir" -type f \
      -not -path '*/.git/*' -not -path '*/.git' \
      -not -name '*.events.jsonl' -not -name '*.log' -not -name '*.result' \
      2>/dev/null | head -n 60
    return
  fi
  if find "$dir" -maxdepth 0 -newermt "@$since" >/dev/null 2>&1; then
    find "$dir" -type f -newermt "@$since" \
      -not -path '*/.git/*' -not -path '*/.git' \
      -not -name '*.events.jsonl' -not -name '*.log' -not -name '*.result' \
      2>/dev/null | head -n 60
  else
    ref=$(mktemp) || return 1
    ts=$(date -r "$since" '+%Y%m%d%H%M.%S' 2>/dev/null || date -d "@$since" '+%Y%m%d%H%M.%S' 2>/dev/null || true)
    if [ -n "$ts" ] && touch -t "$ts" "$ref" 2>/dev/null; then
      find "$dir" -type f -newer "$ref" \
        -not -path '*/.git/*' -not -path '*/.git' \
        -not -name '*.events.jsonl' -not -name '*.log' -not -name '*.result' \
        2>/dev/null | head -n 60
    fi
    rm -f -- "$ref"
  fi
}

print_workdir_state() {
  local dir=$1 since=$2 out diff_stat
  if [ -z "$dir" ] || [ ! -d "$dir" ]; then
    printf '(workdir not found)\n'
    return
  fi
  if git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    out=$({
      git -C "$dir" status --short 2>/dev/null
      diff_stat=$(git -C "$dir" diff --stat 2>/dev/null)
      if [ -n "$diff_stat" ]; then
        printf '%s\n' "$diff_stat"
      fi
    } | head -n 60)
    if [ -n "$out" ]; then printf '%s\n' "$out"; else printf '(clean)\n'; fi
  else
    out=$(find_modified_files "$dir" "$since")
    if [ -n "$out" ]; then printf '%s\n' "$out"; else printf '(no modified files since start)\n'; fi
  fi
}

# 1. # Continuation
printf '# Continuation\n\n'
printf 'The previous worker (%s, %s) stopped at its usage limit after %s minutes.\n' "$engine" "$model" "$minutes"
printf 'Continue the task from the CURRENT state of the workdir without redoing finished parts.\n\n'

# 2. # Original task
printf '# Original task\n\n'
cat -- "$brief"
printf '\n\n'

# 3. # Progress so far
printf '# Progress so far\n\n'
if [ -z "$events" ] || [ ! -f "$events" ] || [ ! -r "$events" ]; then
  printf 'no progress log\n'
elif [ "$engine" = "gemini" ]; then
  print_gemini_progress "$events"
else
  print_codex_progress "$events"
fi
printf '\n'

# 4. # Workdir state
printf '# Workdir state\n\n'
print_workdir_state "$workdir" "$started_at"
printf '\n'

# 5. Closing instruction
printf 'Verify what exists in the workdir, finish the remaining acceptance criteria, report as the original brief asks, and state which parts were inherited.\n'
