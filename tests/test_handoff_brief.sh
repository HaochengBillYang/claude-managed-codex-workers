#!/bin/bash
# Tests handoff-brief.sh with fixture run records, events, and workdirs.
# Never runs real codex or agy. bash 3.2 compatible; works with BSD and GNU tools.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
BRIEF_CMD=$REPO/skills/codex/scripts/handoff-brief.sh
TEMP=$(mktemp -d); trap 'rm -rf "$TEMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }

contains() {
  case $1 in *"$2"*) return 0;; *) return 1;; esac
}

assert_has() {
  if contains "$2" "$3"; then ok "$1"; else bad "$1 (missing '$3')"; fi
}

assert_lacks() {
  if contains "$2" "$3"; then bad "$1 (unexpected '$3')"; else ok "$1"; fi
}

echo '== handoff-brief.sh: Codex events, caps, and section order'
codex_dir="$TEMP/codex-work"
mkdir -p "$codex_dir"
cat > "$TEMP/codex-brief.md" <<'EOF'
Build widget X and add unit tests.
Acceptance:
- widget X works
- tests pass
EOF

# 12 messages (last one > 300 chars) and 20 commands (with /bin/zsh -lc prefix)
long_msg=$(printf 'A%.0s' $(seq 1 350))
{
  i=1
  while [ "$i" -le 11 ]; do
    printf '{"type":"item.completed","item":{"type":"agent_message","text":"codex-msg-%02d"}}\n' "$i"
    i=$((i+1))
  done
  printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$long_msg"
  i=1
  while [ "$i" -le 20 ]; do
    printf '{"type":"item.completed","item":{"type":"command_execution","command":"/bin/zsh -lc echo cmd-%02d"}}\n' "$i"
    i=$((i+1))
  done
} > "$TEMP/codex.events.jsonl"

jq -n \
  --arg id "20261201-010000-100" \
  --arg name "codex-brief" \
  --arg batch "test" \
  --arg brief "$TEMP/codex-brief.md" \
  --arg workdir "$codex_dir" \
  --arg effort "medium" \
  --arg sandbox "workspace-write" \
  --arg model "gpt-6.2-sol" \
  --argjson started_at 1700000000 \
  --argjson ended_at 1700000720 \
  --arg status "failed" \
  --arg failure "rate_limit" \
  --arg events "$TEMP/codex.events.jsonl" \
  '{$id,$name,$batch,$brief,$workdir,$effort,$sandbox,$model,$started_at,$ended_at,$status,$failure,$events}' \
  > "$TEMP/codex-record.json"

out_codex=$("$BRIEF_CMD" "$TEMP/codex-record.json" 2>"$TEMP/codex.err")
rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$TEMP/codex.err" ]; then
  ok 'codex record exits 0 with empty stderr'
else
  bad "codex record exit=$rc stderr=$(cat "$TEMP/codex.err")"
fi

assert_has   'continuation header mentions engine, model, and minutes' "$out_codex" 'codex, gpt-6.2-sol'
assert_has   'continuation header reports 12 minutes'                 "$out_codex" '12 minutes'
assert_has   'original brief included verbatim'                       "$out_codex" 'Build widget X and add unit tests.'
assert_has   'codex keeps recent messages (msg 05..11)'               "$out_codex" 'codex-msg-05'
assert_lacks 'codex caps messages at last 8 (drops msg 04)'           "$out_codex" 'codex-msg-04'
msg_301=$(printf 'A%.0s' $(seq 1 301))
assert_lacks 'codex truncates message to max 300 chars'               "$out_codex" "$msg_301"
assert_has   'codex keeps recent commands (cmd-06..20)'               "$out_codex" 'echo cmd-06'
assert_lacks 'codex caps commands at last 15 (drops cmd-05)'          "$out_codex" 'echo cmd-05'
assert_lacks 'codex strips /bin/zsh -lc prefix'                       "$out_codex" '/bin/zsh -lc'
assert_has   'closing instruction present'                            "$out_codex" 'which parts were inherited'

# Verify section order
order_ok=$(printf '%s\n' "$out_codex" | awk '
  /^# Continuation$/ { a=NR }
  /^# Original task$/ { b=NR }
  /^# Progress so far$/ { c=NR }
  /^# Workdir state$/ { d=NR }
  /which parts were inherited/ { e=NR }
  END { if (a && b && c && d && e && a<b && b<c && c<d && d<e) print "yes"; else print "no" }
')
if [ "$order_ok" = "yes" ]; then
  ok 'sections appear in required order'
else
  bad 'sections out of order'
fi

echo '== handoff-brief.sh: Gemini events (deltas concatenated per step, tools listed)'
gemini_dir="$TEMP/gemini-work"
mkdir -p "$gemini_dir"
printf 'Finish feature Y.\n' > "$TEMP/gemini-brief.md"
{
  i=1
  while [ "$i" -le 10 ]; do
    printf '{"event":"step_update","step_update":{"step_index":%d,"step_type":"agent_response","text_delta":"step-%02d-partA "}}\n' "$i" "$i"
    printf '{"event":"step_update","step_update":{"step_index":%d,"step_type":"agent_response","text_delta":"step-%02d-partB"}}\n' "$i" "$i"
    i=$((i+1))
  done
  i=1
  while [ "$i" -le 18 ]; do
    printf '{"event":"step_update","step_update":{"step_type":"tool","state":"ACTIVE","tool_name":"write_file","tool_info":{"parameters":{"Path":"file-%02d.txt"}}}}\n' "$i"
    i=$((i+1))
  done
} > "$TEMP/gemini.events.jsonl"

jq -n \
  --arg id "20261201-020000-200" \
  --arg name "gemini-brief" \
  --arg batch "test" \
  --arg brief "$TEMP/gemini-brief.md" \
  --arg workdir "$gemini_dir" \
  --arg effort "high" \
  --arg sandbox "workspace-write" \
  --arg engine "gemini" \
  --arg model "gemini-3-pro" \
  --argjson started_at 1700000000 \
  --argjson ended_at 1700000300 \
  --arg status "failed" \
  --arg failure "rate_limit" \
  --arg events "$TEMP/gemini.events.jsonl" \
  '{$id,$name,$batch,$brief,$workdir,$effort,$sandbox,$engine,$model,$started_at,$ended_at,$status,$failure,$events}' \
  > "$TEMP/gemini-record.json"

out_gemini=$("$BRIEF_CMD" "$TEMP/gemini-record.json" 2>/dev/null)
assert_has   'gemini header mentions gemini, gemini-3-pro' "$out_gemini" 'gemini, gemini-3-pro'
assert_has   'gemini concatenates text deltas per step'   "$out_gemini" 'step-03-partA step-03-partB'
assert_lacks 'gemini caps messages at last 8 (drops 02)'  "$out_gemini" 'step-02-partA'
assert_has   'gemini lists recent tools with params'      "$out_gemini" 'write_file (Path=file-18.txt)'
assert_has   'gemini keeps tool 04 (last 15 of 18)'       "$out_gemini" 'file-04.txt'
assert_lacks 'gemini caps tools at last 15 (drops 03)'    "$out_gemini" 'file-03.txt'

echo '== handoff-brief.sh: git workdir state and 60-line cap'
git_dir="$TEMP/git-work"
mkdir -p "$git_dir"
git -C "$git_dir" init -q
git -C "$git_dir" config user.email "test@example.com"
git -C "$git_dir" config user.name "Test"
printf 'hello\n' > "$git_dir/tracked.txt"
git -C "$git_dir" add tracked.txt
git -C "$git_dir" commit -q -m "init"
printf 'hello\nworld\n' > "$git_dir/tracked.txt"

jq --arg w "$git_dir" '.workdir = $w' "$TEMP/codex-record.json" > "$TEMP/git-record.json"
out_git=$("$BRIEF_CMD" "$TEMP/git-record.json" 2>/dev/null)
assert_has 'git workdir shows modified file in status'   "$out_git" ' M tracked.txt'
assert_has 'git workdir shows diff stat'                 "$out_git" '1 file changed, 1 insertion(+)'

# Test 60-line cap on workdir state
i=1
while [ "$i" -le 75 ]; do
  printf 'x\n' > "$git_dir/untracked-$i.txt"
  i=$((i+1))
done
out_git_cap=$("$BRIEF_CMD" "$TEMP/git-record.json" 2>/dev/null)
workdir_lines=$(printf '%s\n' "$out_git_cap" | awk '
  /^# Workdir state$/ { in_ws=1; next }
  in_ws && /which parts were inherited/ { in_ws=0 }
  in_ws && NF > 0 { count++ }
  END { print count+0 }
')
if [ "$workdir_lines" -le 60 ] && [ "$workdir_lines" -ge 55 ]; then
  ok "git workdir state capped at 60 lines (got $workdir_lines)"
else
  bad "git workdir state line count=$workdir_lines (expected <= 60)"
fi

echo '== handoff-brief.sh: non-git workdir state'
nongit_dir="$TEMP/nongit-work"
mkdir -p "$nongit_dir/.git"
touch -t 202311140000.00 "$nongit_dir/old.txt"
touch -t 202311150000.00 "$nongit_dir/new.txt"
touch -t 202311150000.00 "$nongit_dir/.git/config"
touch -t 202311150000.00 "$nongit_dir/run.events.jsonl"
touch -t 202311150000.00 "$nongit_dir/run.log"
touch -t 202311150000.00 "$nongit_dir/run.result"
# started_at = 1700000000 (2023-11-14T22:13:20Z -> between 202311140000 and 202311150000 in all timezones? Wait: use epoch-relative touch!)
start_epoch=1700000000
# Ensure old is clearly before and new is clearly after regardless of timezone:
# 2023-11-14 22:13:20 UTC is between 2023-11-13 and 2023-11-16 in every timezone on Earth.
touch -t 202311130000.00 "$nongit_dir/old.txt"
touch -t 202311160000.00 "$nongit_dir/new.txt"
touch -t 202311160000.00 "$nongit_dir/.git/config"
touch -t 202311160000.00 "$nongit_dir/run.events.jsonl"
touch -t 202311160000.00 "$nongit_dir/run.log"
touch -t 202311160000.00 "$nongit_dir/run.result"

jq --arg w "$nongit_dir" --argjson s "$start_epoch" '.workdir = $w | .started_at = $s' "$TEMP/codex-record.json" > "$TEMP/nongit-record.json"
out_nongit=$("$BRIEF_CMD" "$TEMP/nongit-record.json" 2>/dev/null)
assert_has   'non-git lists new file'                 "$out_nongit" 'new.txt'
assert_lacks 'non-git omits old file'                 "$out_nongit" 'old.txt'
assert_lacks 'non-git excludes .git'                  "$out_nongit" '.git/config'
assert_lacks 'non-git excludes *.events.jsonl'        "$out_nongit" 'run.events.jsonl'
assert_lacks 'non-git excludes *.log'                 "$out_nongit" 'run.log'
assert_lacks 'non-git excludes *.result'              "$out_nongit" 'run.result'

echo '== handoff-brief.sh: missing events and error handling'
jq --arg e "$TEMP/does-not-exist.events.jsonl" '.events = $e' "$TEMP/codex-record.json" > "$TEMP/noevt-record.json"
out_noevt=$("$BRIEF_CMD" "$TEMP/noevt-record.json" 2>/dev/null)
rc=$?
if [ "$rc" -eq 0 ]; then ok 'missing events file still exits 0'; else bad "missing events exit=$rc"; fi
assert_has 'missing events file says no progress log' "$out_noevt" 'no progress log'

if "$BRIEF_CMD" "$TEMP/missing-record.json" >/dev/null 2>&1; then
  bad 'missing record should exit nonzero'
else
  ok 'missing record exits nonzero'
fi

printf 'not-json\n' > "$TEMP/bad.json"
if "$BRIEF_CMD" "$TEMP/bad.json" >/dev/null 2>&1; then
  bad 'invalid JSON record should exit nonzero'
else
  ok 'invalid JSON record exits nonzero'
fi

jq --arg b "$TEMP/missing-brief.md" '.brief = $b' "$TEMP/codex-record.json" > "$TEMP/nobrief-record.json"
if "$BRIEF_CMD" "$TEMP/nobrief-record.json" >/dev/null 2>&1; then
  bad 'missing brief should exit nonzero'
else
  ok 'missing brief exits nonzero'
fi

echo
printf 'PASS: %d  FAIL: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
