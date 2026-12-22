#!/bin/bash
set -u
set -o pipefail
. "$(dirname "${BASH_SOURCE[0]}")/portable.sh"   # Windows: jq shim (no-op elsewhere)
shopt -s nullglob

script_dir=$(cd "$(dirname "$0")" && pwd) || exit 1
queue_dir=${CODEX_QUEUE_DIR:-"$HOME/.claude/codex-queue"}
runs_dir=${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}
usage_cmd=${CODEX_USAGE_CMD:-"$script_dir/codex-usage.sh"}
run_cmd=${CODEX_RUN_CMD:-"$script_dir/codex-run.sh"}
# Windows runs the Gemini lane too (agy.exe, since 2026-12-05). If agy is missing or signed out,
# gemini-usage.sh reports STATUS=UNKNOWN and nothing is routed to Gemini.
gemini_usage_cmd=${GEMINI_USAGE_CMD:-"$script_dir/gemini-usage.sh"}
gemini_run_cmd=${GEMINI_RUN_CMD:-"$script_dir/gemini-run.sh"}
handoff_brief_cmd=${HANDOFF_BRIEF_CMD:-"$script_dir/handoff-brief.sh"}

fail() { printf 'codex-queue: %s\n' "$*" >&2; exit 1; }
usage() {
  cat >&2 <<'EOF'
Usage: codex-queue.sh add <effort> <sandbox> <workdir> <brief> [--batch NAME] [--priority N] [--model M] [--engine codex|gemini|auto] [--force]
       codex-queue.sh list [--json]
       codex-queue.sh drain [--max N] [--dry-run]
       codex-queue.sh handoff [--dry-run]
       codex-queue.sh failed [--json]
       codex-queue.sh requeue <id>
       codex-queue.sh remove <id>
       codex-queue.sh prune
EOF
  exit 2
}

lock_queue() {
  local owner holder attempts=0
  mkdir -p -- "$queue_dir" || exit 1
  lock_dir=$queue_dir/${1:-.lock}
  until mkdir -- "$lock_dir" 2>/dev/null; do
    # Only the process that removes the dead holder's marker can remove the
    # directory. An empty directory may have a holder about to publish its PID.
    for owner in "$lock_dir"/pid-*; do
      holder=${owner##*/pid-}
      [[ $holder =~ ^[1-9][0-9]*$ ]] && ! pid_alive "$holder" &&
        rm -- "$owner" 2>/dev/null &&
        rm -f -- "$lock_dir/entry" && rmdir -- "$lock_dir" 2>/dev/null && continue 2
      break
    done
    [[ ${1:-} == .add-lock && $attempts -lt 100 ]] || fail "cannot acquire queue lock: $lock_dir"
    attempts=$((attempts + 1))
    sleep 0.05
  done
  lock_owner=$lock_dir/pid-$$
  trap 'rm -f -- "$lock_owner"; rmdir -- "$lock_dir"' EXIT
  printf '%s\n' "$$" > "$lock_owner" || exit 1
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

publish_queue_entry() {
  local json_base=$1 timestamp created staging id
  timestamp=$(date '+%Y%m%d-%H%M%S %s') || return 1
  created=${timestamp##* }
  while :; do
    staging=$(mktemp -d "$queue_dir/.${timestamp% *}-XXXX") || return 1
    id=${staging##*/.}
    [[ ! -e $queue_dir/$id.json ]] && break
    rmdir -- "$staging" || return 1
  done
  if jq --arg id "$id" --argjson created_at "$created" \
    '{$id} + . + {$created_at, status: "queued", launched_at: null, run_log: null}' <<< "$json_base" > "$staging/entry" &&
    mv -f -- "$staging/entry" "$queue_dir/$id.json"; then
    rmdir -- "$staging" || return 1
    printf '%s\n' "$id"
  else
    rm -f -- "$staging/entry"
    rmdir -- "$staging"
    return 1
  fi
}

add_entry() {
  [[ $# -ge 4 ]] || usage
  local effort=$1 sandbox=$2 workdir=$3 brief=$4
  local force=no batch=adhoc priority=0 model='null' engine=codex name entry_json id
  shift 4
  case $effort in low|medium|high) ;; *) usage ;; esac
  case $sandbox in read-only|workspace-write) ;; *) usage ;; esac
  while [[ $# -gt 0 ]]; do
    if [[ $1 == --force ]]; then force=yes; shift; continue; fi
    [[ $# -ge 2 ]] || usage
    case $1 in
      --batch) batch=$2 ;;
      --priority) [[ $2 =~ ^-?(0|[1-9][0-9]*)$ ]] || usage; priority=$2 ;;
      --model) model=$(jq -n --arg model "$2" '$model') || exit 1 ;;
      --engine)
        case $2 in
          codex|gemini|auto) engine=$2 ;;
          *) usage ;;
        esac
        ;;
      *) usage ;;
    esac
    shift 2
  done
  [[ -d $workdir ]] || fail "workdir is not a directory: $workdir"
  [[ -f $brief ]] || fail "brief is not a file: $brief"
  case $workdir in /*|[A-Za-z]:[/\\]*) ;; *) workdir=$PWD/$workdir ;; esac
  case $brief in /*|[A-Za-z]:[/\\]*) ;; *) brief=$PWD/$brief ;; esac
  name=${brief##*/}
  name=${name%.md}

  # Serialize duplicate checks and publication while allowing adds during
  # drain's usage check.
  lock_queue .add-lock
  if [[ $force == no ]]; then check_duplicate "$brief" || exit 1; fi
  entry_json=$(jq -n --arg name "$name" --arg batch "$batch" \
    --arg brief "$brief" --arg workdir "$workdir" --arg effort "$effort" \
    --arg sandbox "$sandbox" --arg engine "$engine" --argjson model "$model" \
    --argjson priority "$priority" \
    '{$name, $batch, $brief, $workdir, $effort, $sandbox, $engine, $model, $priority}') || exit 1
  id=$(publish_queue_entry "$entry_json") || exit 1
  printf '%s\n' "$id"
}

queued_entries() {
  local record
  for record in "$queue_dir"/*.json; do
    # An entry can disappear while listing if remove or prune runs concurrently.
    cat -- "$record" 2>/dev/null || [[ ! -e $record ]] || return 1
  done | jq -cs '[.[] | select(.status == "queued")] | sort_by(-.priority, .created_at, .id)'
}

pid_alive() {
  [[ $1 =~ ^[1-9][0-9]*$ ]] && kill -0 "$1" 2>/dev/null
}

check_duplicate() {
  local brief=$1 record existing_brief status since marker pid pids
  for record in "$queue_dir"/*.json; do
    existing_brief=$(jq -r '.brief' "$record") || {
      [[ ! -e $record ]] && continue
      return 1
    }
    [[ $brief == "$existing_brief" || $brief -ef "$existing_brief" ]] || continue
    status=$(jq -r '.status' "$record") || return 1
    case $status in
      queued) fail "brief already has a queued entry: $brief (use --force)" ;;
      launched)
        marker=$queue_dir/.launch-${record##*/}
        marker=${marker%.json}
        if [[ -f $marker ]]; then
          pid=$(cat -- "$marker" 2>/dev/null) || pid=
          if pid_alive "$pid"; then
            fail "brief already has a running launch: $brief (use --force)"
          fi
          if [[ -z $pid ]]; then
            for marker in "$queue_dir"/.lock/pid-*; do
              if pid_alive "${marker##*/pid-}"; then
                fail "brief already has a launch starting: $brief (use --force)"
              fi
            done
          fi
        fi
        since=$(jq -r '.launched_at // 0' "$record") || return 1
        for marker in "$runs_dir"/*.json; do
          pids=$(jq -r --arg brief "$existing_brief" --argjson since "$since" '
            select(.brief == $brief and .status == "running" and (.started_at // $since) >= $since) | .pid
          ' "$marker") || {
            [[ ! -e $marker ]] && continue
            return 1
          }
          if pid_alive "$pids"; then
            fail "brief already has a running launch: $brief (use --force)"
          fi
        done
        ;;
    esac
  done
  return 0
}

occupied_slots() {
  local record fields status pid engine launcher published=' ' codex_count=0 gemini_count=0 entry_file
  for record in "$runs_dir"/*.json; do
    fields=$(jq -r '[.status, .pid, (.engine // "codex")] | @tsv' "$record" 2>/dev/null) || continue
    IFS=$'\t' read -r status pid engine <<< "$fields"
    if [[ $status == running ]] && pid_alive "$pid"; then
      case $engine in
        gemini) gemini_count=$((gemini_count + 1)) ;;
        *) codex_count=$((codex_count + 1)) ;;
      esac
    fi
    case $status in
      running|done|failed|killed)
        # The launcher PID is in the record ID. The JSON pid is the worker PID.
        launcher=${record##*-}
        published="$published${launcher%.json} "
        ;;
    esac
  done
  for record in "$queue_dir"/.launch-*; do
    pid=$(cat -- "$record" 2>/dev/null) || continue
    if pid_alive "$pid" && [[ $published != *" $pid "* ]]; then
      entry_file=$queue_dir/${record##*/.launch-}.json
      engine=codex
      if [[ -f $entry_file ]]; then
        engine=$(jq -r '.launched_engine // .engine // "codex"' "$entry_file" 2>/dev/null) || engine=codex
      fi
      case $engine in
        gemini) gemini_count=$((gemini_count + 1)) ;;
        *) codex_count=$((codex_count + 1)) ;;
      esac
    elif [[ $dry_run == no ]]; then
      rm -f -- "$record" || return 1
    fi
  done
  printf '%s %s\n' "$codex_count" "$gemini_count"
}

usage_status() { # prints "<STATUS> <5h used %>" (100 when unknown) from one usage call
  local out status=UNKNOWN pct=
  if out=$("$1"); then
    out=${out//$'\r'/}
    case ${out##*$'\n'} in
      STATUS=OK|STATUS=OK\ *) status=OK ;;
      STATUS=THROTTLE|STATUS=THROTTLE\ *) status=THROTTLE ;;
      STATUS=SQUEEZE|STATUS=SQUEEZE\ *) status=SQUEEZE ;;
      STATUS=BLOCKED|STATUS=BLOCKED\ *) status=BLOCKED ;;
    esac
    pct=$(printf '%s\n' "$out" | sed -n 's/^ *5-hour window: \([0-9][0-9]*\)% used.*/\1/p' | head -1)
    # A tier with no 5h window ("5-hour window: none", e.g. Google AI Pro on Windows) is limited only
    # by its weekly window, so the weekly use stands in for the 5h figure. Without this the engine
    # counts as 100% used and `auto` never picks it while the other engine is allowed.
    if [[ -z $pct ]] && grep -q '^ *5-hour window: none' <<< "$out"; then
      pct=$(printf '%s\n' "$out" | sed -n 's/^ *Weekly window: \([0-9][0-9]*\)% used.*/\1/p' | head -1)
    fi
  fi
  printf '%s %s\n' "$status" "${pct:-100}"
}

engine_slots() {
  local status=$1 occupied=$2 max=$3 slots=0
  case $status in
    OK) slots=$((max - occupied)) ;;
    THROTTLE|SQUEEZE) slots=$((1 - occupied)) ;;
  esac
  (( slots > 0 )) || slots=0
  printf '%s\n' "$slots"
}

engine_allows() {
  local status=$1 slots=$2 selected=$3 effort=$4 priority=$5
  (( selected < slots )) || return 1
  case $status in
    OK) return 0 ;;
    THROTTLE) [[ $effort == low ]] ;;
    SQUEEZE) [[ $effort == low ]] && (( priority < 0 )) ;;
    *) return 1 ;;
  esac
}

launch_entry() {
  local chosen_engine=$1 chosen_run_cmd now
  case $chosen_engine in
    gemini) chosen_run_cmd=$gemini_run_cmd ;;
    *) chosen_run_cmd=$run_cmd ;;
  esac
  command -v "$chosen_run_cmd" >/dev/null || {
    printf 'codex-queue: runner is unavailable: %s\n' "$chosen_run_cmd" >&2
    return 1
  }
  now=$(date +%s) || return 1
  jq --argjson now "$now" --arg log "$log" --arg engine "$chosen_engine" \
    '.status = "launched" | .launched_at = $now | .run_log = $log | .launched_engine = $engine' <<< "$entry" > "$lock_dir/entry" &&
    mv -f -- "$lock_dir/entry" "$queue_dir/$id.json" || {
    rm -f -- "$lock_dir/entry"
    return 1
  }
  # Run nohup in the foreground so its own errors reach drain. Its shell
  # detaches the runner and reports errors during the startup check.
  if (
    export CODEX_BATCH="$batch"
    if [[ -n $model ]]; then
      # Explicit-engine entries pass their model as given. An `auto` entry may land on either
      # engine, so its model is passed only when it belongs to the chosen one (gemini-* for
      # Gemini, anything else for Codex); otherwise that engine's default model is used.
      case ${engine:-codex}:$chosen_engine:$model in
        auto:gemini:gemini-*|gemini:gemini:*) export GEMINI_MODEL="$model" ;;
        auto:gemini:*|auto:codex:gemini-*) ;;
        *) export CODEX_MODEL="$model" ;;
      esac
    fi
    nohup /bin/bash -c '
      "$@" 3>&- &
      pid=$!
      printf "%s\n" "$pid" >&3 || exit 1
      sleep 0.1
      if kill -0 "$pid" 2>/dev/null; then exit 0; fi
      wait "$pid"
      rc=$?
      # A runner that already recorded a run did start successfully.
      for record in "${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}"/*-"$pid".json; do
        [[ ! -f $record ]] || exit 0
      done
      exit "$rc"
    ' codex-queue-launch "$chosen_run_cmd" "$effort" "$sandbox" "$workdir" "$brief"
  ) </dev/null > "$log" 2>&1; then
    return 0
  fi
  if ! { printf '%s\n' "$entry" > "$lock_dir/entry" &&
    mv -f -- "$lock_dir/entry" "$queue_dir/$id.json"; }; then
    rm -f -- "$lock_dir/entry"
    fail "could not restore queued entry after launch failure: $id"
  fi
  printf 'codex-queue: could not launch %s (log: %s)\n' "$id" "$log" >&2
  return 1
}

lookup_priority() {
  local orig_brief=$1 qfile
  for qfile in "$queue_dir"/*.json; do
    cat -- "$qfile" 2>/dev/null || [[ ! -e $qfile ]] || return 1
  done | jq -cs --arg b "$orig_brief" '[.[] | select(.brief == $b)] | sort_by(.created_at) | last | .priority // 0'
}

run_handoff() {
  local dry_run=$1 quiet=$2
  local handoff_codex_slots handoff_gemini_slots
  local record entry orig_run_id orig_brief workdir sandbox effort orig_batch orig_engine priority
  local new_engine claude_candidates='' unqueued_failures='' handoff_count=0 cont_brief name cont_batch entry_json id tmp qfile

  handoff_codex_slots=$(engine_slots "$status" "$codex_occupied" 4)
  handoff_gemini_slots=$(engine_slots "$gemini_status" "$gemini_occupied" 4)

  for record in "$runs_dir"/*.json; do
    entry=$(jq -c 'select(.failure == "rate_limit" and (.handed_off_to == null) and ((.brief // "") | endswith(".cont.md") | not))' "$record") || {
      [[ ! -e $record ]] && continue
      exit 1
    }
    [[ -n $entry ]] || continue
    # Safety (PM review, 2026-12-01): only hand off RECENT failures (ended within
    # CODEX_HANDOFF_MAX_AGE seconds, default 6 h) of work that came FROM THIS QUEUE (a launched
    # entry with the same brief). Direct codex-run/gemini-run launches belong to the session that
    # started them; they are only reported (UNQUEUED_LIMIT_FAILURES), never continued silently.
    local ended_ok queued_origin
    ended_ok=$(jq -r --argjson now "$(date +%s)" --argjson max "${CODEX_HANDOFF_MAX_AGE:-21600}" \
      '((.ended_at // 0) >= ($now - $max))' <<< "$entry") || exit 1
    [[ $ended_ok == true ]] || continue
    queued_origin=$(for qfile in "$queue_dir"/*.json; do cat -- "$qfile" 2>/dev/null; done |
      jq -s --arg b "$(jq -r '.brief // ""' <<< "$entry")" 'any(.[]; .brief == $b and .status == "launched")') || exit 1
    if [[ $queued_origin != true ]]; then
      unqueued_failures="${unqueued_failures:+$unqueued_failures }$(jq -r '.id // ""' <<< "$entry")"
      continue
    fi
    {
      IFS= read -r -d '' orig_run_id && IFS= read -r -d '' orig_brief && IFS= read -r -d '' workdir &&
        IFS= read -r -d '' sandbox && IFS= read -r -d '' effort && IFS= read -r -d '' orig_batch &&
        IFS= read -r -d '' orig_engine && IFS= read -r -d '' priority
    } < <(jq -j '[(.id // ""), (.brief // ""), (.workdir // ""), (.sandbox // "workspace-write"), (.effort // "medium"), (.batch // "adhoc"), (.engine // "codex"), (.priority // "")] | (.[] | tostring) + "\u0000"' <<< "$entry") || exit 1

    if [[ -z $priority ]]; then
      priority=$(lookup_priority "$orig_brief") || exit 1
    fi

    local both_blocked=no
    case $orig_engine in
      gemini)
        if engine_allows "$status" "$handoff_codex_slots" 0 "$effort" "$priority"; then
          new_engine=codex
        else
          new_engine=gemini
          if ! engine_allows "$gemini_status" "$handoff_gemini_slots" 0 "$effort" "$priority"; then
            both_blocked=yes
          fi
        fi
        ;;
      *)
        if engine_allows "$gemini_status" "$handoff_gemini_slots" 0 "$effort" "$priority"; then
          new_engine=gemini
        else
          new_engine=codex
          if ! engine_allows "$status" "$handoff_codex_slots" 0 "$effort" "$priority"; then
            both_blocked=yes
          fi
        fi
        ;;
    esac

    if [[ $dry_run == yes ]]; then
      if [[ $quiet == no ]]; then
        printf 'Would handoff %s -> %s\n' "$orig_run_id" "$new_engine"
      fi
      continue
    fi

    command -v "$handoff_brief_cmd" >/dev/null || fail "handoff-brief is unavailable: $handoff_brief_cmd"
    cont_brief=${orig_brief%.md}.cont.md
    if ! { "$handoff_brief_cmd" "$record" > "$cont_brief.tmp" && mv -f -- "$cont_brief.tmp" "$cont_brief"; }; then
      rm -f -- "$cont_brief.tmp"
      fail "could not write continuation brief: $cont_brief"
    fi

    name=${cont_brief##*/}
    name=${name%.md}
    cont_batch="$orig_batch ↪"
    entry_json=$(jq -n --arg name "$name" --arg batch "$cont_batch" \
      --arg brief "$cont_brief" --arg workdir "$workdir" --arg effort "$effort" \
      --arg sandbox "$sandbox" --arg engine "$new_engine" --arg continues "$orig_run_id" \
      --argjson priority "$priority" \
      '{$name, $batch, $brief, $workdir, $effort, $sandbox, $engine, model: null, $priority, $continues}') || exit 1
    id=$(publish_queue_entry "$entry_json") || exit 1

    tmp=$(mktemp "$record.XXXXXX") || exit 1
    if ! { jq --arg id "$id" '.handed_off_to = $id' "$record" > "$tmp" &&
      mv -f -- "$tmp" "$record"; }; then
      rm -f -- "$tmp"
      fail "could not mark run record as handed off: $record"
    fi

    handoff_count=$((handoff_count + 1))
    if [[ $both_blocked == yes ]]; then
      claude_candidates="${claude_candidates:+$claude_candidates }$id"
    fi
    if [[ $quiet == no ]]; then
      printf '%s\n' "$id"
    fi
  done

  if [[ $quiet == no ]]; then
    printf 'HANDOFF=%s CLAUDE_CANDIDATES=%s UNQUEUED_LIMIT_FAILURES=%s\n' "$handoff_count" "$claude_candidates" "$unqueued_failures"
  fi
}

handoff() {
  local dry_run=no status=UNKNOWN gemini_status=UNKNOWN codex_5h gemini_5h slots_out
  local codex_occupied=0 gemini_occupied=0
  while [[ $# -gt 0 ]]; do
    case $1 in
      --dry-run) dry_run=yes ;;
      *) usage ;;
    esac
    shift
  done
  if [[ $dry_run == no ]]; then lock_queue; fi
  read -r status codex_5h <<< "$(usage_status "$usage_cmd")"
  read -r gemini_status gemini_5h <<< "$(usage_status "$gemini_usage_cmd")"
  slots_out=$(occupied_slots) || exit 1
  IFS=' ' read -r codex_occupied gemini_occupied <<< "$slots_out"
  run_handoff "$dry_run" no
}

drain() {
  local max=4 dry_run=no status=UNKNOWN gemini_status=UNKNOWN slots_out
  local codex_occupied=0 gemini_occupied=0 codex_slots=0 gemini_slots=0
  local entries entry id effort sandbox workdir brief batch model priority engine
  local chosen_engine log codex_selected=0 gemini_selected=0 drained=0 remaining
  while [[ $# -gt 0 ]]; do
    case $1 in
      --max)
        [[ $# -ge 2 && $2 =~ ^(0|[1-9][0-9]*)$ ]] || usage
        max=$2; shift ;;
      --dry-run) dry_run=yes ;;
      *) usage ;;
    esac
    shift
  done
  if [[ $dry_run == no ]]; then lock_queue; fi

  read -r status codex_5h <<< "$(usage_status "$usage_cmd")"
  read -r gemini_status gemini_5h <<< "$(usage_status "$gemini_usage_cmd")"
  slots_out=$(occupied_slots) || exit 1
  IFS=' ' read -r codex_occupied gemini_occupied <<< "$slots_out"
  [[ ${CODEX_HANDOFF:-1} == 0 ]] || run_handoff "$dry_run" yes   # CODEX_HANDOFF=0 turns off automatic continuations
  codex_slots=$(engine_slots "$status" "$codex_occupied" "$max")
  gemini_slots=$(engine_slots "$gemini_status" "$gemini_occupied" "$max")

  entries=$(queued_entries | jq -c '.[]') || exit 1
  while IFS= read -r entry; do
    [[ -n $entry ]] || break
    if (( codex_selected >= codex_slots && gemini_selected >= gemini_slots )); then break; fi
    {
      IFS= read -r -d '' id && IFS= read -r -d '' effort && IFS= read -r -d '' sandbox &&
        IFS= read -r -d '' workdir && IFS= read -r -d '' brief && IFS= read -r -d '' batch &&
        IFS= read -r -d '' model && IFS= read -r -d '' priority && IFS= read -r -d '' engine
    } < <(jq -j '[.id, .effort, .sandbox, .workdir, .brief, .batch, (.model // ""), (.priority // 0), (.engine // "codex")] | (.[] | tostring) + "\u0000"' <<< "$entry") || exit 1
    chosen_engine=
    case $engine in
      codex)
        if engine_allows "$status" "$codex_slots" "$codex_selected" "$effort" "$priority"; then
          chosen_engine=codex
        fi
        ;;
      gemini)
        if engine_allows "$gemini_status" "$gemini_slots" "$gemini_selected" "$effort" "$priority"; then
          chosen_engine=gemini
        fi
        ;;
      auto)
        # Owner, 2026-12-01: an auto entry goes to whichever allowed engine has MORE 5h headroom
        # (lower used %); a tie goes to Codex. On by default since Gemini passed all its gates
        # (2026-12-01); GEMINI_AUTO=0 keeps auto Codex-only.
        codex_ok=no; gemini_ok=no
        engine_allows "$status" "$codex_slots" "$codex_selected" "$effort" "$priority" && codex_ok=yes
        if [[ ${GEMINI_AUTO:-1} == 1 ]]; then
          engine_allows "$gemini_status" "$gemini_slots" "$gemini_selected" "$effort" "$priority" && gemini_ok=yes
        fi
        if [[ $codex_ok == yes && $gemini_ok == yes ]]; then
          if (( ${gemini_5h:-100} < ${codex_5h:-100} )); then chosen_engine=gemini; else chosen_engine=codex; fi
        elif [[ $codex_ok == yes ]]; then
          chosen_engine=codex
        elif [[ $gemini_ok == yes ]]; then
          chosen_engine=gemini
        fi
        ;;
    esac
    [[ -n $chosen_engine ]] || continue
    log=$brief.queue.out
    if [[ $dry_run == yes ]]; then
      printf 'Would launch %s\n' "$id"
    else
      if ! launch_entry "$chosen_engine" 3> "$queue_dir/.launch-$id"; then
        rm -f -- "$queue_dir/.launch-$id"
        exit 1
      fi
      printf '%s\n' "$id"
      drained=$((drained + 1))
    fi
    case $chosen_engine in
      gemini) gemini_selected=$((gemini_selected + 1)) ;;
      *) codex_selected=$((codex_selected + 1)) ;;
    esac
  done <<< "$entries"
  remaining=$(queued_entries | jq 'length') || exit 1
  printf 'DRAINED=%s QUEUED=%s STATUS=%s GEMINI=%s\n' "$drained" "$remaining" "$status" "$gemini_status"
}

case ${1:-} in
  add) shift; add_entry "$@" ;;
  list)
    case $#:${2:-} in
      1:) queued_entries | jq -r '.[] | [.id, .priority, .effort, .sandbox, .name, .batch] | @tsv' ;;
      2:--json) queued_entries ;;
      *) usage ;;
    esac
    ;;
  drain) shift; drain "$@" ;;
  handoff) shift; handoff "$@" ;;
  failed)
    # Launched entries whose latest run record (same brief, started at or after launch) failed.
    [[ $# -le 2 ]] || usage
    out=$(for entry in "$queue_dir"/*.json; do
      jq -c 'select(.status == "launched")' "$entry" 2>/dev/null || exit 1
    done | while IFS= read -r e; do
      brief=$(jq -r '.brief' <<< "$e") || exit 1
      since=$(jq -r '(.launched_at // 0) - 5' <<< "$e") || exit 1
      run=$(for r in "$runs_dir"/*.json; do
        jq -c --arg b "$brief" --argjson s "$since" 'select(.brief == $b and .started_at >= $s)' "$r" 2>/dev/null || exit 1
      done | jq -sc 'sort_by(.started_at) | last // empty') || exit 1
      [[ -n $run ]] || continue
      jq -c --argjson run "$run" 'select($run.status == "failed" or $run.status == "killed")
        | {id, name, batch, effort, priority, brief, workdir,
           failure: ($run.failure // $run.status), exit_code: $run.exit_code, run_id: $run.id}' <<< "$e" || exit 1
    done | jq -s '.') || fail 'could not read failed runs'
    case ${2:-} in
      --json) printf '%s\n' "$out" ;;
      '') jq -r '.[] | [.id, .failure, .effort, .name, .brief] | @tsv' <<< "$out" ;;
      *) usage ;;
    esac
    ;;
  requeue)
    [[ $# -eq 2 && $2 =~ ^[0-9]{8}-[0-9]{6}-[[:alnum:]]{4}$ ]] || usage
    lock_queue
    file=$queue_dir/$2.json
    [[ -f $file ]] || fail "no such entry: $2"
    tmp=$(mktemp "$file.XXXXXX") || exit 1
    if ! { jq '.status = "queued" | .launched_at = null | .run_log = null | .launched_engine = null' "$file" > "$tmp" &&
      mv -f -- "$tmp" "$file"; }; then
      rm -f -- "$tmp"
      fail "could not requeue entry: $2"
    fi
    printf '%s\n' "$2"
    ;;
  remove)
    [[ $# -eq 2 && $2 =~ ^[0-9]{8}-[0-9]{6}-[[:alnum:]]{4}$ ]] || usage
    lock_queue
    rm -f -- "$queue_dir/$2.json"
    ;;
  prune)
    [[ $# -eq 1 ]] || usage
    lock_queue
    now=$(date +%s) || exit 1
    cutoff=$((now - 7 * 24 * 60 * 60))
    for record in "$queue_dir"/*.json; do
      if jq -e --argjson cutoff "$cutoff" \
        '.status == "launched" and (.launched_at | type == "number" and . < $cutoff)' "$record" >/dev/null; then
        rm -f -- "$record" || exit 1
      fi
    done
    ;;
  *) usage ;;
esac
