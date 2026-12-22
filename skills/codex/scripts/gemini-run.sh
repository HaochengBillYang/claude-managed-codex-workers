#!/bin/bash
# Usage: gemini-run.sh <low|medium|high|xhigh> <read-only|workspace-write> <workdir> <brief-file>
# Runs one Gemini worker via gemini-run-once.sh. If that attempt ends `stalled`, or `error` from an
# agy authentication failure (both seen live, e.g. right after the Mac woke), its events and log
# are kept as <brief>.attempt1.events.jsonl / .attempt1.log and the worker is retried ONCE.
# GEMINI_RETRY=0 disables the retry. Each attempt has its own run record (the first stays failed).
set -u
here=$(cd "$(dirname "$0")" && pwd) || exit 1
once=$here/gemini-run-once.sh
RUNS_DIR=${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}
. "$(dirname "${BASH_SOURCE[0]}")/portable.sh"   # Windows: jq shim (no-op elsewhere)
JQ=$(command -v jq) || JQ=/usr/bin/jq
[ $# -eq 4 ] || { echo "usage: gemini-run.sh <effort> <sandbox> <workdir> <brief-file>" >&2; exit 2; }
brief=$4
case $brief in /*|[A-Za-z]:[/\\]*) brief_path=$brief ;; *) brief_path=$PWD/$brief ;; esac

# A signal ends the whole worker: forward it to the running attempt, wait, and never retry.
child=
forward() { [ -n "$child" ] && kill -TERM "$child" 2>/dev/null; [ -n "$child" ] && wait "$child" 2>/dev/null; exit 130; }
trap forward INT TERM HUP
export GEMINI_RUN_ID_PID=$$   # records are named after this wrapper, as with codex-run.sh
run_once() { "$once" "$@" & child=$!; wait "$child"; rc=$?; child=; }

run_once "$@"
[ "$rc" -eq 0 ] && exit 0
[ "${GEMINI_RETRY:-1}" = 0 ] && exit "$rc"

# The record of the attempt that just ended: newest record for this brief.
record=""
for r in $(ls -t "$RUNS_DIR"/*.json 2>/dev/null | head -50); do
  if "$JQ" -e --arg b "$brief_path" '.brief == $b' "$r" >/dev/null 2>&1; then record=$r; break; fi
done
failure=$([ -n "$record" ] && "$JQ" -r '.failure // ""' "$record" 2>/dev/null)
retry=no
case $failure in
  stalled) retry=yes ;;
  error) grep -qiE 'authentication (interrupted|failed)|sign in' "$brief_path.log" 2>/dev/null && retry=yes ;;
esac
[ $retry = yes ] || exit "$rc"

mv -f -- "$brief_path.events.jsonl" "$brief_path.attempt1.events.jsonl" 2>/dev/null
mv -f -- "$brief_path.log" "$brief_path.attempt1.log" 2>/dev/null
echo "gemini-run: attempt 1 failed ($failure); retrying once (attempt 1 kept as $brief_path.attempt1.*)" >&2
sleep 1   # a new second gives the retry its own run-record id (ids are <time>-<pid>)
run_once "$@"
exit "$rc"
