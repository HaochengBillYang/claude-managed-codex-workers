#!/bin/bash
set -u
set -o pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
QUEUE=$REPO/skills/codex/scripts/codex-queue.sh
. "$REPO/skills/codex/scripts/portable.sh"   # Windows: jq.exe CRLF shim for the checks below
# Windows: the queue hands paths on in native C:/ form (as in run records); POSIX elsewhere.
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m -- "$1"; else printf '%s\n' "$1"; fi; }
temp_root=${TMPDIR:-/tmp}
TEMP=$(mktemp -d "${temp_root%/}/codex-queue-test.XXXXXX") || exit 1
trap 'rm -rf -- "$TEMP"' EXIT
PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check() {
  local description=$1 output
  shift
  if output=$("$@" 2>&1); then
    ok "$description"
  else
    bad "$description"
    if [[ -n $output ]]; then printf '%s\n' "$output"; fi
  fi
}
equal() {
  [[ $1 == "$2" ]] || { printf 'Expected:\n%s\nActual:\n%s\n' "$2" "$1"; return 1; }
}
rejects() { ! "$@"; }

cat > "$TEMP/usage stub" <<'EOF'
#!/bin/bash
if [[ -n ${USAGE_GATE:-} ]]; then
  touch "$USAGE_GATE.ready"
  for ((attempt=0; attempt<200; attempt++)); do
    [[ ! -e $USAGE_GATE.open ]] || break
    sleep 0.05
  done
fi
printf 'Usage snapshot\n  5-hour window: %s%% used, resets 23:10\nSTATUS=%s\n' "${CODEX_TEST_5H:-50}" "$QUEUE_TEST_STATUS"
EOF
cat > "$TEMP/run stub" <<'EOF'
#!/bin/bash
jq -es --arg brief "$4" 'any(.[]; .brief == $brief and .status == "launched")' \
  "$CODEX_QUEUE_DIR"/*.json >/dev/null || exit 1
printf 'Stub launched\n'
printf '%s\n' "$CODEX_BATCH" "${CODEX_MODEL:-}" "$@" > "$4.args.tmp" &&
  mv -- "$4.args.tmp" "$4.args"
sleep 3
EOF
cat > "$TEMP/gemini usage stub" <<'EOF'
#!/bin/bash
if [[ ${GEMINI_TEST_5H:-50} == none ]]; then   # weekly-only tier (Google AI Pro on Windows), with CRLF line ends
  printf 'Gemini usage (live)\r\n  5-hour window: none on this tier\r\n  Weekly window: %s%% used (50%% of week elapsed), resets Tue Dec 08 15:35\r\nSTATUS=%s\r\n' "${GEMINI_TEST_WK:-50}" "${GEMINI_TEST_STATUS:-UNKNOWN}"
else
  printf 'Gemini usage (live)\n  5-hour window: %s%% used, resets 06:49\nSTATUS=%s\n' "${GEMINI_TEST_5H:-50}" "${GEMINI_TEST_STATUS:-UNKNOWN}"
fi
EOF
cat > "$TEMP/gemini run stub" <<'EOF'
#!/bin/bash
jq -es --arg brief "$4" 'any(.[]; .brief == $brief and .status == "launched")' \
  "$CODEX_QUEUE_DIR"/*.json >/dev/null || exit 1
printf 'Gemini stub launched\n'
printf '%s\n' "${CODEX_BATCH:-}" "${GEMINI_MODEL:-}" "$@" > "$4.gemini.args.tmp" &&
  mv -- "$4.gemini.args.tmp" "$4.gemini.args"
sleep 3
EOF
cat > "$TEMP/handoff brief stub" <<'EOF'
#!/bin/bash
printf '# Continuation from %s\n' "$1"
EOF
chmod +x "$TEMP/usage stub" "$TEMP/run stub" "$TEMP/gemini usage stub" "$TEMP/gemini run stub" "$TEMP/handoff brief stub" || exit 1
export CODEX_USAGE_CMD="$TEMP/usage stub" CODEX_RUN_CMD="$TEMP/run stub"
export GEMINI_USAGE_CMD="$TEMP/gemini usage stub" GEMINI_RUN_CMD="$TEMP/gemini run stub"
export HANDOFF_BRIEF_CMD="$TEMP/handoff brief stub"
unset CODEX_MODEL GEMINI_MODEL CODEX_BATCH USAGE_GATE

fixture() {
  WORK=$TEMP/$1
  export CODEX_QUEUE_DIR="$WORK/queue" CODEX_RUNS_DIR="$WORK/runs" QUEUE_TEST_STATUS=OK GEMINI_TEST_STATUS=OK
  mkdir -p "$WORK/work dir" "$CODEX_RUNS_DIR" || exit 1
}
enqueue() {
  local effort=$1 name=$2
  shift 2
  touch "$WORK/$name.md" || return 1
  (cd "$WORK" && "$QUEUE" add "$effort" workspace-write 'work dir' "$name.md" "$@")
}
edit_record() {
  local record=$CODEX_QUEUE_DIR/$1.json
  jq "$2" "$record" > "$record.tmp" && mv -- "$record.tmp" "$record"
}
queued_launch() { # a launched queue entry for brief <name>.md, as if this queue had started it
  local q; q=$(enqueue low "$1" --force) && edit_record "$q" '.status = "launched" | .launched_at = 100'
}
wait_for_file() {
  local attempt
  for ((attempt=0; attempt<100; attempt++)); do
    [[ ! -e $1 ]] || return 0
    sleep 0.05
  done
  printf 'File did not appear: %s\n' "$1"
  return 1
}

echo '== Queue entries'
fixture ordering
first=$(enqueue low 'older brief' --priority 10 --batch 'batch one' --model test-model) || exit 1
second=$(enqueue high newer --priority 10) || exit 1
third=$(enqueue medium low-priority --priority -1) || exit 1
edit_record "$first" '.created_at -= 60' || exit 1
edit_record "$third" '.created_at -= 120' || exit 1
check 'add writes the queue entry and resolves relative paths' jq -e \
  --arg id "$first" --arg brief "$WORK/older brief.md" --arg workdir "$WORK/work dir" \
  '.id == $id and .name == "older brief" and .brief == $brief and .workdir == $workdir and
   .batch == "batch one" and .model == "test-model" and .priority == 10 and .effort == "low" and
   .sandbox == "workspace-write" and .status == "queued" and .launched_at == null and .run_log == null' \
  "$CODEX_QUEUE_DIR/$first.json"
check 'list --json sorts by descending priority, then oldest first' \
  equal "$("$QUEUE" list --json | jq -r '.[].id')" "$(printf '%s\n' "$first" "$second" "$third")"
check 'plain list uses the same ordering' \
  equal "$("$QUEUE" list | cut -f1)" "$(printf '%s\n' "$first" "$second" "$third")"
check 'add rejects a missing brief' rejects "$QUEUE" add low read-only "$WORK/work dir" "$WORK/missing.md"
check 'add rejects a missing workdir' rejects "$QUEUE" add low read-only "$WORK/missing" "$WORK/newer.md"
check 'invalid adds create no entries' equal "$("$QUEUE" list --json | jq 'length')" 3
if command -v cygpath >/dev/null 2>&1; then
  printf '# brief\n' > "$WORK/drive.md"
  drive=$("$QUEUE" add low read-only "$(native "$WORK/work dir")" "$(native "$WORK/drive.md")") || exit 1
  check 'add keeps drive-letter paths as given' jq -e \
    --arg brief "$(native "$WORK/drive.md")" --arg workdir "$(native "$WORK/work dir")" \
    '.brief == $brief and .workdir == $workdir' "$CODEX_QUEUE_DIR/$drive.json"
  check 'a drive-letter brief counts as a duplicate of the same /c/ path' \
    rejects "$QUEUE" add low read-only "$WORK/work dir" "$WORK/drive.md"
fi

echo '== Drain limits and status'
fixture ok
first=$(enqueue high 'first brief' --priority 3 --batch 'test batch' --model test-model) || exit 1
second=$(enqueue medium second --priority 2) || exit 1
enqueue low third --priority 1 >/dev/null && enqueue low fourth >/dev/null || exit 1
dead_pid=$(/bin/bash -c 'printf "%s\n" "$$"')
printf '{"status":"running","pid":%s}\n' "$$" > "$CODEX_RUNS_DIR/live.json"
printf '{"status":"running","pid":%s}\n' "$dead_pid" > "$CODEX_RUNS_DIR/dead.json"
output=$("$QUEUE" drain --max 3) || exit 1
check 'OK counts the live PID, ignores the dead PID and prints IDs followed by its summary' \
  equal "$output" "$(printf '%s\n' "$first" "$second" 'DRAINED=2 QUEUED=2 STATUS=OK GEMINI=OK')"
check 'the first stub sees a launched entry before it starts' wait_for_file "$WORK/first brief.md.args"
check 'the second stub sees a launched entry before it starts' wait_for_file "$WORK/second.md.args"
check 'launch passes batch, model and the four launcher arguments' equal \
  "$(cat "$WORK/first brief.md.args")" \
  "$(printf '%s\n' 'test batch' test-model high workspace-write "$(native "$WORK/work dir")" "$(native "$WORK/first brief.md")")"
check 'launch attaches its output log and timestamp to the entry' jq -e --arg log "$WORK/first brief.md.queue.out" \
  '.run_log == $log and .status == "launched" and (.launched_at >= .created_at)' "$CODEX_QUEUE_DIR/$first.json"
check 'launcher output goes to the queue log' grep -Fxq 'Stub launched' "$WORK/first brief.md.queue.out"

fixture throttle
enqueue high high --priority 30 >/dev/null || exit 1
first=$(enqueue low best-low --priority 20) || exit 1
enqueue low next-low --priority 10 >/dev/null || exit 1
export QUEUE_TEST_STATUS='THROTTLE RESETS=1 REASON=test'
output=$("$QUEUE" drain) || exit 1
check 'THROTTLE launches only the first eligible low-effort entry' \
  equal "$output" "$(printf '%s\n' "$first" 'DRAINED=1 QUEUED=2 STATUS=THROTTLE GEMINI=OK')"
check 'THROTTLE runs the low-effort launcher' wait_for_file "$WORK/best-low.md.args"
printf '{"status":"running","pid":%s}\n' "$$" > "$CODEX_RUNS_DIR/throttle-live.json"
check 'THROTTLE launches nothing while a worker is already running' \
  equal "$("$QUEUE" drain)" 'DRAINED=0 QUEUED=2 STATUS=THROTTLE GEMINI=OK'
rm -f "$CODEX_RUNS_DIR/throttle-live.json"
check 'absent model leaves the launcher default in effect' equal "$(sed -n '1,3p' "$WORK/best-low.md.args")" $'adhoc\n\nlow'

fixture no-launch
first=$(enqueue low pending) || exit 1
cp -R -- "$WORK" "$TEMP/before" || exit 1
export QUEUE_TEST_STATUS='BLOCKED UNTIL=1795300212 REASON=test'
check 'BLOCKED launches zero' equal "$("$QUEUE" drain)" 'DRAINED=0 QUEUED=1 STATUS=BLOCKED GEMINI=OK'
export QUEUE_TEST_STATUS=UNKNOWN
check 'UNKNOWN launches zero' equal "$("$QUEUE" drain)" 'DRAINED=0 QUEUED=1 STATUS=UNKNOWN GEMINI=OK'
export QUEUE_TEST_STATUS=OK
check 'dry-run previews the eligible ID and reports actual counts' equal "$("$QUEUE" drain --dry-run)" \
  "$(printf '%s\n' "Would launch $first" 'DRAINED=0 QUEUED=1 STATUS=OK GEMINI=OK')"
check 'BLOCKED, UNKNOWN and dry-run leave entries and logs untouched' diff -r "$TEMP/before" "$WORK"

echo '== Concurrent drain and add'
fixture concurrent
first=$(enqueue low first) || exit 1
USAGE_GATE="$WORK/gate" "$QUEUE" drain --max 1 > "$WORK/drain.out" &
drain_pid=$!
check 'drain holds the lock while usage is running' wait_for_file "$WORK/gate.ready"
check 'drain records the lock holder PID' equal "$(cat "$CODEX_QUEUE_DIR/.lock/pid-$drain_pid")" "$drain_pid"
second=$(enqueue low added-during-drain --priority -1) || exit 1
check 'a competing drain cannot take the lock' rejects "$QUEUE" drain --max 1
touch "$WORK/gate.open"
if wait "$drain_pid"; then
  ok 'lock holder completes successfully'
else
  bad 'lock holder completes successfully'
fi
check 'the concurrent add does not increase the launch limit' \
  equal "$(cat "$WORK/drain.out")" "$(printf '%s\n' "$first" 'DRAINED=1 QUEUED=1 STATUS=OK GEMINI=OK')"
check 'a second drain counts the live launcher before a run record exists' \
  equal "$("$QUEUE" drain --max 1)" 'DRAINED=0 QUEUED=1 STATUS=OK GEMINI=OK'
check 'the concurrent entry is still queued' equal "$("$QUEUE" list --json | jq -r '.[].id')" "$second"

echo '== SQUEEZE, failed and requeue'
fixture squeeze
enqueue low normal-low --priority 5 >/dev/null || exit 1
enqueue medium backlog-medium --priority -1 >/dev/null || exit 1
backlog=$(enqueue low backlog-low --priority -1) || exit 1
export QUEUE_TEST_STATUS='SQUEEZE UNTIL=1795300212 REASON=5h=93%'
check 'SQUEEZE launches only low-effort backlog (priority < 0)' \
  equal "$("$QUEUE" drain)" "$(printf '%s\n' "$backlog" 'DRAINED=1 QUEUED=2 STATUS=SQUEEZE GEMINI=OK')"
wait_for_file "$WORK/backlog-low.md.args" >/dev/null
printf '{"status":"running","pid":%s}\n' "$$" > "$CODEX_RUNS_DIR/squeeze-live.json"
enqueue low backlog-two --priority -2 >/dev/null || exit 1
check 'SQUEEZE launches nothing while a worker is running' \
  equal "$("$QUEUE" drain)" 'DRAINED=0 QUEUED=3 STATUS=SQUEEZE GEMINI=OK'
rm -f "$CODEX_RUNS_DIR/squeeze-live.json"
launched_at=$(jq -r '.launched_at' "$CODEX_QUEUE_DIR/$backlog.json")
jq -n --arg b "$WORK/backlog-low.md" --argjson s "$launched_at" \
  '{id:"r1", brief:$b, status:"failed", exit_code:1, failure:"rate_limit", started_at:$s}' > "$CODEX_RUNS_DIR/r1.json"
check 'failed lists the launched entry whose run hit the limit' \
  equal "$("$QUEUE" failed --json | jq -r '.[] | "\(.id) \(.failure)"')" "$backlog rate_limit"
check 'requeue puts it back in the queue' "$QUEUE" requeue "$backlog"
check 'a requeued entry is queued again with launch fields cleared' jq -e \
  '.status == "queued" and .launched_at == null and .run_log == null' "$CODEX_QUEUE_DIR/$backlog.json"
check 'failed no longer lists a requeued entry' equal "$("$QUEUE" failed --json | jq 'length')" 0
unset QUEUE_TEST_STATUS

echo '== Remove and prune'
fixture maintenance
removed=$(enqueue low remove) || exit 1
old=$(enqueue low old-launched) || exit 1
recent=$(enqueue low recent-launched) || exit 1
queued=$(enqueue low old-queued) || exit 1
edit_record "$old" '.status = "launched" | .launched_at = (now | floor) - 8 * 86400' &&
  edit_record "$recent" '.status = "launched" | .launched_at = (now | floor) - 6 * 86400' &&
  edit_record "$queued" '.created_at -= 8 * 86400' || exit 1
check 'remove succeeds for a queue ID' "$QUEUE" remove "$removed"
check 'remove deletes that entry' test ! -e "$CODEX_QUEUE_DIR/$removed.json"
check 'prune succeeds' "$QUEUE" prune
check 'prune deletes an entry launched over seven days ago' test ! -e "$CODEX_QUEUE_DIR/$old.json"
check 'prune retains recent launched entries' test -f "$CODEX_QUEUE_DIR/$recent.json"
check 'prune retains old queued entries' equal "$("$QUEUE" list --json | jq -r '.[].id')" "$queued"

echo '== Queue hardening'
fixture lock-recovery
first=$(enqueue low pending) || exit 1
mkdir "$CODEX_QUEUE_DIR/.lock" || exit 1
printf '%s\n' "$dead_pid" > "$CODEX_QUEUE_DIR/.lock/pid-$dead_pid"
touch "$CODEX_QUEUE_DIR/.lock/entry"
check 'drain takes over a dead holder with leftover staging data' \
  equal "$("$QUEUE" drain --max 0)" 'DRAINED=0 QUEUED=1 STATUS=OK GEMINI=OK'
check 'recovered lock is released' test ! -e "$CODEX_QUEUE_DIR/.lock"

fixture duplicate
first=$(enqueue low repeat) || exit 1
duplicate_rejected() {
  local output rc=0
  output=$(enqueue low repeat 2>&1) || rc=$?
  [[ $rc -eq 1 && $output == *"$1"* && $output == *--force* ]] || {
    printf 'Unexpected status %s and output: %s\n' "$rc" "$output"
    return 1
  }
}
check 'add rejects an already queued brief with exit 1 and a message' duplicate_rejected 'queued entry'
check 'add --force overrides a queued duplicate' enqueue low repeat --force
second=$("$QUEUE" list --json | jq -r --arg id "$first" '.[] | select(.id != $id) | .id') || exit 1
"$QUEUE" remove "$second" >/dev/null || exit 1
"$QUEUE" drain --max 1 >/dev/null || exit 1
check 'add rejects a live launcher before its run record exists' duplicate_rejected 'running launch'
rm -f "$CODEX_QUEUE_DIR/.launch-$first"
jq -n --arg brief "$WORK/repeat.md" --argjson pid "$$" \
  '{status:"running", $brief, $pid, started_at:(now | floor)}' > "$CODEX_RUNS_DIR/live.json"
check 'add rejects a launched brief with a live worker PID' duplicate_rejected 'running launch'
check 'add --force overrides a running duplicate' enqueue low repeat --force
second=$("$QUEUE" list --json | jq -r '.[0].id') || exit 1
"$QUEUE" remove "$second" >/dev/null || exit 1
jq --argjson pid "$dead_pid" '.pid = $pid' "$CODEX_RUNS_DIR/live.json" > "$WORK/run.tmp" &&
  mv "$WORK/run.tmp" "$CODEX_RUNS_DIR/live.json" || exit 1
check 'add accepts a launched brief whose worker PID is dead' enqueue low repeat

fixture errors
first=$(enqueue low pending) || exit 1
edit_record "$first" '.status = "launched" | .launched_at = 1' || exit 1
mkdir "$WORK/stubs" || exit 1
for stub in jq mv; do
  printf '#!/bin/bash\nexit 42\n' > "$WORK/stubs/$stub"
  chmod +x "$WORK/stubs/$stub" || exit 1
  check "requeue fails when $stub fails" rejects env PATH="$WORK/stubs:$PATH" "$QUEUE" requeue "$first"
  rm -f "$WORK/stubs/$stub"
  check "requeue leaves no temporary file after $stub fails" \
    equal "$(find "$CODEX_QUEUE_DIR" -type f)" "$CODEX_QUEUE_DIR/$first.json"
done
check 'failed requeue leaves the launched record intact' jq -e \
  '.status == "launched" and .launched_at == 1' "$CODEX_QUEUE_DIR/$first.json"
printf 'invalid JSON\n' > "$CODEX_QUEUE_DIR/bad.json"
printf '{"status":"queued"}\n' > "$CODEX_QUEUE_DIR/z.json"
check 'failed --json reports a queue record error even before a valid record' rejects "$QUEUE" failed --json
rm -f "$CODEX_QUEUE_DIR/bad.json"
printf 'invalid JSON\n' > "$CODEX_RUNS_DIR/bad.json"
printf '{}\n' > "$CODEX_RUNS_DIR/z.json"
check 'failed reports a run record error even before a valid record' rejects "$QUEUE" failed

fixture launch-errors
first=$(enqueue low pending) || exit 1
queued_after_failure() {
  jq -e '.status == "queued" and .launched_at == null and .run_log == null' \
    "$CODEX_QUEUE_DIR/$first.json" >/dev/null &&
    [[ ! -e $CODEX_QUEUE_DIR/.launch-$first ]]
}
mkdir "$WORK/pending.md.queue.out"
check 'drain fails when it cannot open the log' rejects "$QUEUE" drain
check 'a log open failure leaves the entry queued and clears the launch marker' queued_after_failure
rmdir "$WORK/pending.md.queue.out"
check 'drain fails when the runner is missing' rejects env CODEX_RUN_CMD="$WORK/missing" "$QUEUE" drain
check 'a missing runner leaves the entry queued and clears the launch marker' queued_after_failure
mkdir "$WORK/stubs"
printf '#!/bin/bash\nexit 42\n' > "$WORK/stubs/nohup"
chmod +x "$WORK/stubs/nohup" || exit 1
check 'drain propagates an error from nohup' rejects env PATH="$WORK/stubs:$PATH" "$QUEUE" drain
check 'a nohup error restores the queued entry and clears the launch marker' queued_after_failure
printf '#!/nonexistent-queue-test-interpreter\n' > "$WORK/broken-runner"
chmod +x "$WORK/broken-runner" || exit 1
check 'drain fails when the runner cannot exec' rejects env CODEX_RUN_CMD="$WORK/broken-runner" "$QUEUE" drain
check 'a runner exec error restores the queued entry and clears the launch marker' queued_after_failure

echo '== Gemini lane routing'
export GEMINI_AUTO=1   # these cases test auto routing with the Gemini split switched on
fixture gemini-routing
codex_only=$(enqueue low codex-only --priority 30) || exit 1
legacy=$(enqueue low legacy-no-engine --priority 25) || exit 1
edit_record "$legacy" 'del(.engine)' || exit 1
gemini_only=$(enqueue medium gemini-only --priority 20 --engine gemini --model g-custom) || exit 1
auto_entry=$(enqueue high auto-task --priority 10 --engine auto) || exit 1
check 'add stores default engine codex' jq -e '.engine == "codex"' "$CODEX_QUEUE_DIR/$codex_only.json"
check 'add --engine gemini stores engine gemini' jq -e '.engine == "gemini"' "$CODEX_QUEUE_DIR/$gemini_only.json"
check 'add --engine auto stores engine auto' jq -e '.engine == "auto"' "$CODEX_QUEUE_DIR/$auto_entry.json"
check 'add rejects invalid --engine' rejects "$QUEUE" add low read-only "$WORK/work dir" "$WORK/codex-only.md" --engine bogus

export QUEUE_TEST_STATUS='BLOCKED REASON=test' GEMINI_TEST_STATUS=OK
output=$("$QUEUE" drain --max 1) || exit 1
check 'when Codex is BLOCKED and Gemini is OK, only gemini-only runs up to max=1' \
  equal "$output" "$(printf '%s\n' "$gemini_only" 'DRAINED=1 QUEUED=3 STATUS=BLOCKED GEMINI=OK')"
check 'gemini runner receives the launch' wait_for_file "$WORK/gemini-only.md.gemini.args"
check 'gemini launch records launched_engine and GEMINI_MODEL' jq -e \
  '.launched_engine == "gemini"' "$CODEX_QUEUE_DIR/$gemini_only.json"
check 'gemini runner receives GEMINI_MODEL' equal \
  "$(sed -n '1,3p' "$WORK/gemini-only.md.gemini.args")" $'adhoc\ng-custom\nmedium'

output=$("$QUEUE" drain --max 2) || exit 1
check 'auto entry falls back to Gemini when Codex is BLOCKED and Gemini has a slot' \
  equal "$output" "$(printf '%s\n' "$auto_entry" 'DRAINED=1 QUEUED=2 STATUS=BLOCKED GEMINI=OK')"
check 'auto fallback runs on gemini runner' wait_for_file "$WORK/auto-task.md.gemini.args"
check 'auto fallback records launched_engine gemini' jq -e \
  '.launched_engine == "gemini"' "$CODEX_QUEUE_DIR/$auto_entry.json"

fixture auto-model
auto_codex_model=$(enqueue low auto-codex-model --engine auto --model gpt-6.2-sol) || exit 1
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=OK
"$QUEUE" drain >/dev/null || exit 1
check 'an auto entry with a Codex model routed to Gemini does not pass that model' wait_for_file "$WORK/auto-codex-model.md.gemini.args"
check 'Gemini receives an empty GEMINI_MODEL for a Codex model name' equal \
  "$(sed -n '2p' "$WORK/auto-codex-model.md.gemini.args")" ''

fixture auto-both-blocked
auto_blocked=$(enqueue low auto-blocked --engine auto) || exit 1
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=BLOCKED
check 'auto entry stays queued when both Codex and Gemini are BLOCKED' \
  equal "$("$QUEUE" drain)" 'DRAINED=0 QUEUED=1 STATUS=BLOCKED GEMINI=BLOCKED'
check 'auto entry remains queued' jq -e '.status == "queued"' "$CODEX_QUEUE_DIR/$auto_blocked.json"

export QUEUE_TEST_STATUS=OK GEMINI_TEST_STATUS=OK
output=$("$QUEUE" drain) || exit 1
check 'auto entry prefers Codex when Codex is OK' \
  equal "$output" "$(printf '%s\n' "$auto_blocked" 'DRAINED=1 QUEUED=0 STATUS=OK GEMINI=OK')"
check 'auto entry on Codex uses codex runner' wait_for_file "$WORK/auto-blocked.md.args"
check 'auto entry on Codex records launched_engine codex' jq -e \
  '.launched_engine == "codex"' "$CODEX_QUEUE_DIR/$auto_blocked.json"

export GEMINI_AUTO=0
fixture auto-off
auto_off=$(enqueue low auto-off --engine auto) || exit 1
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=OK
check 'with GEMINI_AUTO=0, an auto entry never goes to Gemini' \
  equal "$("$QUEUE" drain)" 'DRAINED=0 QUEUED=1 STATUS=BLOCKED GEMINI=OK'
unset GEMINI_AUTO
fixture auto-default
auto_default=$(enqueue low auto-default --engine auto) || exit 1
QUEUE_TEST_STATUS=BLOCKED "$QUEUE" drain >/dev/null || exit 1
check 'by default (GEMINI_AUTO unset) a blocked Codex sends an auto entry to Gemini' \
  jq -e '.launched_engine == "gemini"' "$CODEX_QUEUE_DIR/$auto_default.json"

export GEMINI_AUTO=1 QUEUE_TEST_STATUS=OK GEMINI_TEST_STATUS=OK
fixture auto-headroom-gemini
h1=$(enqueue low h1 --engine auto) || exit 1
CODEX_TEST_5H=60 GEMINI_TEST_5H=20 "$QUEUE" drain >/dev/null || exit 1
check 'auto goes to Gemini when Gemini has more 5h headroom' jq -e '.launched_engine == "gemini"' "$CODEX_QUEUE_DIR/$h1.json"
fixture auto-headroom-codex
h2=$(enqueue low h2 --engine auto) || exit 1
CODEX_TEST_5H=20 GEMINI_TEST_5H=60 "$QUEUE" drain >/dev/null || exit 1
check 'auto goes to Codex when Codex has more 5h headroom' jq -e '.launched_engine == "codex"' "$CODEX_QUEUE_DIR/$h2.json"
fixture auto-headroom-tie
h3=$(enqueue low h3 --engine auto) || exit 1
CODEX_TEST_5H=40 GEMINI_TEST_5H=40 "$QUEUE" drain >/dev/null || exit 1
check 'a headroom tie goes to Codex' jq -e '.launched_engine == "codex"' "$CODEX_QUEUE_DIR/$h3.json"
fixture auto-weekly-only-gemini
h4=$(enqueue low h4 --engine auto) || exit 1
CODEX_TEST_5H=30 GEMINI_TEST_5H=none GEMINI_TEST_WK=20 "$QUEUE" drain >/dev/null || exit 1
check 'auto uses weekly use for a Gemini tier with no 5h window (20% < 30%: Gemini)' \
  jq -e '.launched_engine == "gemini"' "$CODEX_QUEUE_DIR/$h4.json"
fixture auto-weekly-only-codex
h5=$(enqueue low h5 --engine auto) || exit 1
CODEX_TEST_5H=30 GEMINI_TEST_5H=none GEMINI_TEST_WK=70 "$QUEUE" drain >/dev/null || exit 1
check 'auto stays on Codex when a weekly-only Gemini tier is more used (70% > 30%)' \
  jq -e '.launched_engine == "codex"' "$CODEX_QUEUE_DIR/$h5.json"
unset GEMINI_AUTO

fixture per-engine-slots
printf '{"status":"running","pid":%s}\n' "$$" > "$CODEX_RUNS_DIR/codex-absent.json"
printf '{"status":"running","pid":%s,"engine":"codex"}\n' "$$" > "$CODEX_RUNS_DIR/codex-explicit.json"
printf '{"status":"running","pid":%s,"engine":"gemini"}\n' "$$" > "$CODEX_RUNS_DIR/gemini-one.json"
c1=$(enqueue low c1 --priority 20) || exit 1
g1=$(enqueue low g1 --priority 10 --engine gemini) || exit 1
export QUEUE_TEST_STATUS=OK GEMINI_TEST_STATUS=OK
check 'per-engine slots: 2 Codex running and 1 Gemini running with max=2 leaves 0 Codex and 1 Gemini slot' \
  equal "$("$QUEUE" drain --max 2)" "$(printf '%s\n' "$g1" 'DRAINED=1 QUEUED=1 STATUS=OK GEMINI=OK')"
wait_for_file "$WORK/g1.md.gemini.args" >/dev/null
check 'per-engine launch marker blocks second Gemini launch before run record exists' \
  equal "$("$QUEUE" drain --max 2)" 'DRAINED=0 QUEUED=1 STATUS=OK GEMINI=OK'

rm -f "$CODEX_RUNS_DIR"/*.json "$CODEX_QUEUE_DIR"/.launch-*
launched_at=$(jq -r '.launched_at' "$CODEX_QUEUE_DIR/$g1.json")
jq -n --arg b "$WORK/g1.md" --argjson s "$launched_at" \
  '{id:"gr1", brief:$b, engine:"gemini", status:"failed", exit_code:1, failure:"rate_limit", started_at:$s}' \
  > "$CODEX_RUNS_DIR/gr1.json"
check 'failed lists failed Gemini runs by brief path' \
  equal "$("$QUEUE" failed --json | jq -r '.[] | "\(.id) \(.failure)"')" "$g1 rate_limit"

echo '== Handoff on limit'
fixture handoff-codex-to-gemini
orig_q=$(enqueue high task-one --priority 5 --batch 'my batch' --model gpt-6.2-sol) || exit 1
edit_record "$orig_q" '.status = "launched" | .launched_at = 100' || exit 1
jq -n --arg b "$WORK/task-one.md" --arg w "$WORK/work dir" \
  '{id:"run-c1", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"high", batch:"my batch", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-c1.json"
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=OK
output=$("$QUEUE" handoff) || exit 1
cont_id=$(printf '%s\n' "$output" | sed -n '1p')
check 'codex rate_limit (absent engine) hands off to gemini when Gemini is OK' \
  equal "$output" "$(printf '%s\n' "$cont_id" 'HANDOFF=1 CLAUDE_CANDIDATES= UNQUEUED_LIMIT_FAILURES=')"
check 'continuation brief is written by HANDOFF_BRIEF_CMD' \
  equal "$(cat "$WORK/task-one.cont.md")" "# Continuation from $CODEX_RUNS_DIR/run-c1.json"
check 'continuation queue entry preserves fields, sets batch suffix, continues, and engine gemini' jq -e \
  --arg id "$cont_id" --arg brief "$WORK/task-one.cont.md" --arg w "$WORK/work dir" \
  '.id == $id and .brief == $brief and .workdir == $w and .sandbox == "workspace-write" and
   .effort == "high" and .priority == 5 and .batch == "my batch ↪" and .continues == "run-c1" and
   .engine == "gemini" and .model == null and .status == "queued"' \
  "$CODEX_QUEUE_DIR/$cont_id.json"
check 'original run record is marked with handed_off_to' jq -e \
  --arg id "$cont_id" '.handed_off_to == $id' "$CODEX_RUNS_DIR/run-c1.json"
check 'a second handoff creates nothing for an already handed-off record' \
  equal "$("$QUEUE" handoff)" 'HANDOFF=0 CLAUDE_CANDIDATES= UNQUEUED_LIMIT_FAILURES='

fixture handoff-blocked
queued_launch task-two >/dev/null || exit 1
jq -n --arg b "$WORK/task-two.md" --arg w "$WORK/work dir" \
  '{id:"run-c2", brief:$b, workdir:$w, sandbox:"read-only", effort:"high", batch:"b2", engine:"codex", priority:3, status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-c2.json"
export QUEUE_TEST_STATUS=OK GEMINI_TEST_STATUS=BLOCKED
output=$("$QUEUE" handoff) || exit 1
c2_id=$(printf '%s\n' "$output" | sed -n '1p')
check 'codex rate_limit queues for codex without CLAUDE_CANDIDATES when Gemini is BLOCKED and Codex is OK' \
  equal "$output" "$(printf '%s\n' "$c2_id" 'HANDOFF=1 CLAUDE_CANDIDATES= UNQUEUED_LIMIT_FAILURES=')"
check 'continuation entry has engine codex when Gemini is BLOCKED' jq -e \
  '.engine == "codex" and .continues == "run-c2"' "$CODEX_QUEUE_DIR/$c2_id.json"

queued_launch task-three >/dev/null || exit 1
jq -n --arg b "$WORK/task-three.md" --arg w "$WORK/work dir" \
  '{id:"run-c3", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"high", batch:"b3", engine:"codex", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-c3.json"
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=BLOCKED
output=$("$QUEUE" handoff) || exit 1
c3_id=$(printf '%s\n' "$output" | sed -n '1p')
check 'codex rate_limit appears in CLAUDE_CANDIDATES when both engines are BLOCKED' \
  equal "$output" "$(printf '%s\n' "$c3_id" "HANDOFF=1 CLAUDE_CANDIDATES=$c3_id UNQUEUED_LIMIT_FAILURES=")"
check 'both-blocked continuation is still queued for codex' jq -e \
  '.engine == "codex" and .status == "queued"' "$CODEX_QUEUE_DIR/$c3_id.json"

fixture handoff-gemini-to-codex
queued_launch gem >/dev/null || exit 1
jq -n --arg b "$WORK/gem.md" --arg w "$WORK/work dir" \
  '{id:"run-g1", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"medium", batch:"gb", engine:"gemini", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-g1.json"
export QUEUE_TEST_STATUS=OK GEMINI_TEST_STATUS=BLOCKED
output=$("$QUEUE" handoff) || exit 1
g_cont_id=$(printf '%s\n' "$output" | sed -n '1p')
check 'gemini rate_limit hands off to codex when Codex is OK' \
  equal "$output" "$(printf '%s\n' "$g_cont_id" 'HANDOFF=1 CLAUDE_CANDIDATES= UNQUEUED_LIMIT_FAILURES=')"
check 'gemini continuation has engine codex' jq -e \
  '.engine == "codex" and .continues == "run-g1"' "$CODEX_QUEUE_DIR/$g_cont_id.json"

fixture handoff-no-chain-and-ignored
jq -n --arg b "$WORK/already.cont.md" --arg w "$WORK/work dir" \
  '{id:"run-cont", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"low", batch:"b ↪", engine:"gemini", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-cont.json"
jq -n --arg b "$WORK/stalled.md" --arg w "$WORK/work dir" \
  '{id:"run-s", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"low", batch:"b", status:"failed", exit_code:1, failure:"stalled", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-s.json"
jq -n --arg b "$WORK/err.md" --arg w "$WORK/work dir" \
  '{id:"run-e", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"low", batch:"b", status:"failed", exit_code:1, failure:"error", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-e.json"
jq -n --arg b "$WORK/denied.md" --arg w "$WORK/work dir" \
  '{id:"run-d", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"low", batch:"b", status:"failed", exit_code:1, failure:"denied", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-d.json"
export QUEUE_TEST_STATUS=OK GEMINI_TEST_STATUS=OK
check 'handoff skips .cont.md records and non-rate_limit failures (stalled, error, denied)' \
  equal "$("$QUEUE" handoff)" 'HANDOFF=0 CLAUDE_CANDIDATES= UNQUEUED_LIMIT_FAILURES='
check '.cont.md record is not marked handed_off_to' jq -e 'has("handed_off_to") | not' "$CODEX_RUNS_DIR/run-cont.json"

fixture handoff-dry-run
queued_launch dry >/dev/null || exit 1
jq -n --arg b "$WORK/dry.md" --arg w "$WORK/work dir" \
  '{id:"run-dry", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"low", batch:"b", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-dry.json"
cp -R -- "$WORK" "$TEMP/handoff-before" || exit 1
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=OK
check 'handoff --dry-run previews without creating or marking' \
  equal "$("$QUEUE" handoff --dry-run)" "$(printf '%s\n' 'Would handoff run-dry -> gemini' 'HANDOFF=0 CLAUDE_CANDIDATES= UNQUEUED_LIMIT_FAILURES=')"
check 'handoff --dry-run leaves workspace untouched' diff -r "$TEMP/handoff-before" "$WORK"

fixture handoff-drain
queued_launch drain-task >/dev/null || exit 1
jq -n --arg b "$WORK/drain-task.md" --arg w "$WORK/work dir" \
  '{id:"run-drain", brief:$b, workdir:$w, sandbox:"workspace-write", effort:"medium", batch:"db", engine:"codex", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-drain.json"
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=OK
output=$("$QUEUE" drain) || exit 1
d_cont_id=$(printf '%s\n' "$output" | sed -n '1p')
check 'drain creates and launches the continuation' \
  equal "$output" "$(printf '%s\n' "$d_cont_id" 'DRAINED=1 QUEUED=0 STATUS=BLOCKED GEMINI=OK')"
check 'drain-created continuation launches on gemini runner' wait_for_file "$WORK/drain-task.cont.md.gemini.args"
check 'drain marks original run record with handed_off_to' jq -e \
  --arg id "$d_cont_id" '.handed_off_to == $id' "$CODEX_RUNS_DIR/run-drain.json"

echo '== Handoff safety (PM review)'
fixture handoff-safety
export QUEUE_TEST_STATUS=BLOCKED GEMINI_TEST_STATUS=OK
touch "$WORK/direct.md" "$WORK/old.md" "$WORK/off.md"
# A direct launch (no queue entry) by another session: reported, never continued.
jq -n --arg b "$WORK/direct.md" --arg w "$WORK/work dir" \
  '{id:"run-direct", brief:$b, workdir:$w, batch:"other session", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-direct.json"
# A queued run that failed long ago: ignored.
queued_launch old >/dev/null || exit 1
jq -n --arg b "$WORK/old.md" --arg w "$WORK/work dir" \
  '{id:"run-old", brief:$b, workdir:$w, batch:"old", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:((now|floor) - 86400)}' \
  > "$CODEX_RUNS_DIR/run-old.json"
check 'a direct (non-queue) limit failure is only reported, and an old one is ignored' \
  equal "$("$QUEUE" handoff)" 'HANDOFF=0 CLAUDE_CANDIDATES= UNQUEUED_LIMIT_FAILURES=run-direct'
check 'the direct failure is not marked handed off' jq -e '.handed_off_to == null' "$CODEX_RUNS_DIR/run-direct.json"
queued_launch off >/dev/null || exit 1
jq -n --arg b "$WORK/off.md" --arg w "$WORK/work dir" \
  '{id:"run-off", brief:$b, workdir:$w, batch:"off", status:"failed", exit_code:1, failure:"rate_limit", started_at:100, ended_at:(now|floor)}' \
  > "$CODEX_RUNS_DIR/run-off.json"
CODEX_HANDOFF=0 "$QUEUE" drain >/dev/null || exit 1
check 'CODEX_HANDOFF=0 makes drain create no continuation' jq -e '.handed_off_to == null' "$CODEX_RUNS_DIR/run-off.json"
check 'CODEX_HANDOFF=0 writes no continuation brief' test ! -e "$WORK/off.cont.md"

echo "== $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
