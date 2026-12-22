#!/bin/bash
# End-to-end check of the Claude ⇄ Codex worker setup on this machine (macOS, or Windows under Git Bash).
# Spends a real Codex run (~1% of the 5h window); --gui adds a Calculator run.
#   tests/e2e.sh [--gui] [--keep] [--no-gemini]   (a Gemini section runs when agy is installed)
set -u
GUI=no; KEEP=no; GEMINI=yes
for a in "$@"; do case $a in --gui) GUI=yes;; --keep) KEEP=yes;; --no-gemini) GEMINI=no;; *) echo "unknown arg $a"; exit 2;; esac; done

REPO=$(cd "$(dirname "$0")/.." && pwd)
SCRIPTS=$HOME/.claude/skills/codex/scripts
RUNS=$HOME/.claude/codex-runs
WORK=$(mktemp -d "${TMPDIR:-/tmp}/codex-e2e.XXXXXX")
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
cleanup() { [ $KEEP = yes ] && echo "kept: $WORK" || rm -rf "$WORK"; }
trap cleanup EXIT
# Same jq discovery as the skill scripts (Git Bash can't see winget's Links alias).
JQ=$(command -v jq || true)
if [ -z "$JQ" ] && [ -n "${LOCALAPPDATA:-}" ]; then
  JQ=$(ls "$LOCALAPPDATA"/Microsoft/WinGet/Packages/jqlang.jq_*/jq.exe 2>/dev/null | head -1)
fi
JQ=${JQ:-jq}
# Run records store native paths on Windows (cygpath -m), so match against that form.
WORK_REC=$WORK
command -v cygpath >/dev/null 2>&1 && WORK_REC=$(cygpath -m "$WORK")

echo "== 1. Install"
check "jq available" test -x "$JQ"
check "skill installed" test -x "$SCRIPTS/codex-run.sh" -a -x "$SCRIPTS/codex-usage.sh"
check "installed skill matches repo" diff -rq "$REPO/skills/codex" "$HOME/.claude/skills/codex"
if command -v claude >/dev/null; then
  # Read the entry's Status: line (a folder-marketplace install adds a "Read from:" line before it).
  check "codex-workers plugin installed and enabled" sh -c 'claude plugin list 2>/dev/null | awk "/codex-workers@/{f=1} f && /Status:/{print; exit}" | grep -q enabled'
else bad "claude CLI on PATH"; fi

echo "== 2. Usage budget"
usage=$("$SCRIPTS/codex-usage.sh" 2>&1); status=$(printf '%s\n' "$usage" | tail -1)
check "usage script ends with a STATUS line" sh -c "printf '%s' '$status' | grep -qE '^STATUS=(OK|THROTTLE|BLOCKED|UNKNOWN)'"
echo "     $status"
# A Codex block skips only the Codex live runs; the Gemini lane and plugin checks still run.
codex_live=yes
case $status in STATUS=BLOCKED*) codex_live=no; echo "Codex is BLOCKED; skipping the live Codex worker and GUI runs.";; esac

if [ $codex_live = yes ]; then
echo "== 3. Live worker (low effort, workspace-write)"
cat > "$WORK/brief-e2e.md" <<'EOF'
# Task
Create a file named e2e.txt in the current directory containing exactly the single line: worker-ok
Then run `cat e2e.txt`.
# Constraints
Touch nothing else. Do not commit.
# Report back
The output of `cat e2e.txt`.
EOF
CODEX_BATCH="e2e" "$SCRIPTS/codex-run.sh" low workspace-write "$WORK" "$WORK/brief-e2e.md" > "$WORK/run.out" 2>&1
rc=$?
check "codex-run.sh exited 0" test $rc -eq 0
check "worker wrote the file" sh -c "[ \"\$(cat '$WORK/e2e.txt' 2>/dev/null)\" = worker-ok ]"
check "result file is non-empty" test -s "$WORK/brief-e2e.md.result"
check "event stream has thread.started" grep -q '"thread.started"' "$WORK/brief-e2e.md.events.jsonl"
check "event stream has turn.completed" grep -q '"turn.completed"' "$WORK/brief-e2e.md.events.jsonl"
rec=$(grep -l "\"brief\": \"$WORK_REC/brief-e2e.md\"" "$RUNS"/*.json 2>/dev/null | head -1)
check "run record written" test -n "$rec"
[ -n "$rec" ] && check "run record: batch=e2e, status=done, exit_code=0" \
  "$JQ" -e '.batch=="e2e" and .status=="done" and .exit_code==0 and .ended_at!=null' "$rec"
check "wrapper printed usage afterwards" grep -q '^STATUS=' "$WORK/run.out"

if [ $GUI = yes ]; then
  echo "== 4. GUI (Calculator, always-allowed)"
  cat > "$WORK/brief-gui.md" <<'EOF'
# Task
Using computer use, open Calculator (macOS: cua.getApp; Windows: sky.launch_app with calc.exe, then activate_window), compute 1234 × 56 by clicks or keystrokes, read the display, then quit Calculator. Do not use shell commands for the math.
# Report back
Only the number shown on the display, digits only, no separators. If blocked, the exact error.
EOF
  CODEX_BATCH="e2e" "$SCRIPTS/codex-run.sh" low workspace-write "$WORK" "$WORK/brief-gui.md" > "$WORK/gui.out" 2>&1
  check "Calculator shows 69104" grep -q '69,\?104' "$WORK/brief-gui.md.result"
fi
fi  # codex_live

# Same agy lookup as the Gemini scripts: AGY_BIN, ~/.local/bin, PATH, the Windows installer, winget.
AGY=${AGY_BIN:-}
if [ -z "$AGY" ]; then
  for c in "$HOME/.local/bin/agy" "$(command -v agy 2>/dev/null)" "${LOCALAPPDATA:-$HOME/AppData/Local}/agy/bin/agy.exe" \
           "$(ls "${LOCALAPPDATA:-$HOME/AppData/Local}"/Microsoft/WinGet/Packages/Google.AntigravityCLI_*/agy.exe 2>/dev/null | head -1)"; do
    [ -n "$c" ] && [ -x "$c" ] && { AGY=$c; break; }
  done
fi
if [ $GEMINI = yes ] && [ -x "$AGY" ]; then
  echo "== 4b. Gemini lane (agy)"
  gstatus=$("$SCRIPTS/gemini-usage.sh" --live 2>&1 | tail -1)
  check "gemini usage script ends with a STATUS line" sh -c "printf '%s' '$gstatus' | grep -qE '^STATUS=(OK|THROTTLE|SQUEEZE|BLOCKED|UNKNOWN)'"
  echo "     $gstatus"
  case $gstatus in
    STATUS=BLOCKED*|STATUS=UNKNOWN*) echo "     Gemini not usable now; skipping the live Gemini worker." ;;
    *)
      mkdir -p "$WORK/gemini"
      cat > "$WORK/gemini/brief-gemini.md" <<'EOF'
# Task
Create a file named e2e.txt in the current directory containing exactly the single line: gemini-ok
Then reply with only: DONE
# Constraints
Touch nothing else.
EOF
      CODEX_BATCH="e2e" "$SCRIPTS/gemini-run.sh" low workspace-write "$WORK/gemini" "$WORK/gemini/brief-gemini.md" > "$WORK/gemini/run.out" 2>&1
      grc=$?
      check "gemini-run.sh exited 0" test $grc -eq 0
      check "gemini worker wrote the file" sh -c "[ \"\$(cat '$WORK/gemini/e2e.txt' 2>/dev/null)\" = gemini-ok ]"
      check "gemini event stream has init and result" sh -c "grep -q '\"event\":\"init\"' '$WORK/gemini/brief-gemini.md.events.jsonl' && grep -q '\"event\":\"result\"' '$WORK/gemini/brief-gemini.md.events.jsonl'"
      grec=$(grep -l "\"brief\": \"$WORK_REC/gemini/brief-gemini.md\"" "$RUNS"/*.json 2>/dev/null | head -1)
      check "gemini run record written" test -n "$grec"
      [ -n "$grec" ] && check "gemini record: engine=gemini, status=done, exit_code=0" \
        "$JQ" -e '.engine=="gemini" and .status=="done" and .exit_code==0' "$grec"
      [ -n "$grec" ] && check "gemini record has the run's token usage" "$JQ" -e '.tokens.total_tokens > 0' "$grec"
      [ -n "$grec" ] && echo "     tokens: $("$JQ" -c '.tokens' "$grec" | tr -d '\r')"
      ;;
  esac
fi

if command -v claude >/dev/null; then
  echo "== 5. Plugin self-test"
  check "claude plugin test plugins/codex-workers" claude plugin test "$REPO/plugins/codex-workers"
fi

echo "== $PASS passed, $FAIL failed"
[ $codex_live = yes ] || echo "   (incomplete: Codex was BLOCKED, so its live runs did not run)"
[ $FAIL -eq 0 ] && [ $codex_live = yes ]
