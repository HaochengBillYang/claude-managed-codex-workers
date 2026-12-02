#!/bin/bash
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
RUN=$REPO/skills/codex/scripts/job-progress.sh
log=$(mktemp)
trap 'rm -f -- "$log"' EXIT

PASS=0
FAIL=0
check() {
  local description=$1 expected=$2 actual
  cat > "$log"
  if actual=$("$RUN" "$log") && [ "$actual" = "$expected" ]; then
    PASS=$((PASS+1))
    printf '  PASS %s\n' "$description"
  else
    FAIL=$((FAIL+1))
    printf '  FAIL %s (got "%s", expected "%s")\n' "$description" "$actual" "$expected"
  fi
}

check 'shared fixture uses latest per part, floors percent, and takes max ETA' 'render · 42/180 · 23% · ETA 1:57' <<'LOG'
setup line
[progress] stage=bake
[progress] part=gpu0 done=10 total=90 s=2.0 stage=render
[progress] part=gpu1 done=12 total=90 s=1.5 stage=render
noise [progress] broken done=x
[progress] part=gpu0 done=30 total=90 s=1.8 stage=render
LOG

check 'empty log' '' </dev/null
check 'no progress lines' '' <<'LOG'
starting up
almost done
LOG

check 'no seconds omits ETA and replaces an older estimate' 'render · 30/90 · 33%' <<'LOG'
[progress] done=1 total=90 s=2
[progress] done=30 total=90 stage=render
LOG

check 'ETA of an hour or more' '1/63 · 1% · ETA 1h02m' <<'LOG'
[progress] done=1 total=63 s=60
LOG

check 'stage-only progress' 'bake' <<'LOG'
[progress] stage=bake
LOG

check 'stage-only update keeps counts; malformed stage update is ignored' 'saving · 2/4 · 50%' <<'LOG'
[progress] done=2 total=4 stage=render
[progress] stage=saving
[progress] done= stage=ignored
LOG

check 'junk is ignored' '' <<'LOG'
[progressive] done=2 total=3
[progress] broken done=x
noise [progress] done=1.5 total=6 stage=invalid
[progress] total=8 stage=incomplete
LOG

printf '== %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
