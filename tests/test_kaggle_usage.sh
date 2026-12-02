#!/bin/bash
# Tests kaggle-usage.sh with stub kaggle binaries.
# Never runs the real kaggle or keychain. bash 3.2 compatible; works with BSD and GNU tools.
set -u
set -o pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
USAGE=$REPO/skills/codex/scripts/kaggle-usage.sh
TEMP=$(mktemp -d "${TMPDIR:-/tmp}/kaggle-usage-test.XXXXXX") || exit 1
trap 'rm -rf -- "$TEMP"' EXIT

export HOME="$TEMP/home" TZ=UTC0 LC_ALL=C
unset KAGGLE_BIN KAGGLE_API_TOKEN KAGGLE_TOKEN_CMD
mkdir -p "$HOME" "$TEMP/bin" || exit 1

# Failing kaggle on PATH so tests fail loudly if $KAGGLE_BIN is ever ignored.
cat > "$TEMP/bin/kaggle" <<'EOF'
#!/bin/bash
echo "PATH kaggle should never be called when KAGGLE_BIN is set" >&2
exit 99
EOF
chmod +x "$TEMP/bin/kaggle" || exit 1
export PATH="$TEMP/bin:$PATH"

STUB_KAGGLE="$TEMP/bin/kaggle-stub"
PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }

write_stub_json() {
  local json=$1
  cat > "$STUB_KAGGLE" <<EOF
#!/bin/bash
if [ "\${KAGGLE_API_TOKEN:-}" != "test-token" ]; then
  echo "Authentication required to call the Kaggle API." >&2
  exit 1
fi
if [ "\$1 \$2 \$3" != "quota --format json" ]; then
  echo "unexpected args: \$*" >&2
  exit 2
fi
cat <<'JSON'
$json
JSON
EOF
  chmod +x "$STUB_KAGGLE"
}

check_status() {
  local desc=$1 expected_status=$2 json=$3 expected_human=${4:-}
  local output last_line
  write_stub_json "$json" || exit 1
  if output=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo test-token" "$USAGE" 2>&1); then
    last_line=${output##*$'\n'}
    if [[ $last_line == "$expected_status" ]]; then
      if [ -z "$expected_human" ] || printf '%s\n' "$output" | grep -Fq "$expected_human"; then
        ok "$desc"
        return
      fi
    fi
  fi
  bad "$desc"
  printf 'Expected final line: %s\nActual output:\n%s\n' "$expected_status" "${output:-}"
}

echo '== Kaggle usage thresholds (real kaggle 2.2.5 quota shape, captured live 2026-12-01)'
check_status 'OK at 21.5 of 30 h remaining' \
  'STATUS=OK' \
  '[{"resource":"GPU","used":"8.50h","remaining":"21.50h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]' \
  'Kaggle GPU: 21.5 of 30 h left this week'

check_status 'OK at exact 3.0 h boundary' \
  'STATUS=OK' \
  '[{"resource":"GPU","used":"0.00h","remaining":"3.00h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]' \
  'Kaggle GPU: 3 of 30 h left this week'

check_status 'THROTTLE at 2.99 h (< 3 h)' \
  'STATUS=THROTTLE REASON=low_gpu_quota' \
  '[{"resource":"GPU","used":"0.00h","remaining":"2.99h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]'

check_status 'THROTTLE at exact 0.5 h boundary' \
  'STATUS=THROTTLE REASON=low_gpu_quota' \
  '[{"resource":"GPU","used":"0.00h","remaining":"0.50h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]' \
  'Kaggle GPU: 0.5 of 30 h left this week'

check_status 'BLOCKED at 0.49 h (< 0.5 h)' \
  'STATUS=BLOCKED REASON=gpu_quota_exhausted' \
  '[{"resource":"GPU","used":"0.00h","remaining":"0.49h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]' \
  'Kaggle GPU: 0.49 of 30 h left this week'

check_status 'BLOCKED at 0 h remaining' \
  'STATUS=BLOCKED REASON=gpu_quota_exhausted' \
  '[{"resource":"GPU","used":"30.00h","remaining":"0.00h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]' \
  'Kaggle GPU: 0 of 30 h left this week'

check_status 'Minutes unit converted to hours' \
  'STATUS=OK' \
  '[{"resource":"GPU","used":"0.00h","remaining":"1290m","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]' \
  'Kaggle GPU: 21.5 of 30 h left this week'

echo '== Kaggle usage failure modes (fail closed to UNKNOWN)'
cat > "$STUB_KAGGLE" <<'EOF'
#!/bin/bash
echo "Authentication required to call the Kaggle API." >&2
exit 1
EOF
chmod +x "$STUB_KAGGLE"
output=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo test-token" "$USAGE" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=not_signed_in" ]]; then
  ok 'auth error produces STATUS=UNKNOWN REASON=not_signed_in'
else
  bad "auth error (rc=$rc, got: ${output##*$'\n'})"
fi

output=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="exit 1" "$USAGE" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=not_signed_in" ]]; then
  ok 'missing token produces STATUS=UNKNOWN REASON=not_signed_in'
else
  bad "missing token (rc=$rc, got: ${output##*$'\n'})"
fi

cat > "$STUB_KAGGLE" <<'EOF'
#!/bin/bash
echo "{not valid json"
EOF
chmod +x "$STUB_KAGGLE"
output=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo test-token" "$USAGE" 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=unreadable_usage" ]]; then
  ok 'malformed JSON produces STATUS=UNKNOWN REASON=unreadable_usage'
else
  bad "malformed JSON (got: ${output##*$'\n'})"
fi

cat > "$STUB_KAGGLE" <<'EOF'
#!/bin/bash
printf ''
EOF
chmod +x "$STUB_KAGGLE"
output=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo test-token" "$USAGE" 2>&1)
if [[ ${output##*$'\n'} == "STATUS=UNKNOWN REASON=empty_output" ]]; then
  ok 'empty output produces STATUS=UNKNOWN REASON=empty_output'
else
  bad "empty output (got: ${output##*$'\n'})"
fi

check_status 'JSON without GPU fields produces UNKNOWN' \
  'STATUS=UNKNOWN REASON=unreadable_usage' \
  '[{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h"}]'

check_status 'negative remaining value produces UNKNOWN' \
  'STATUS=UNKNOWN REASON=unreadable_usage' \
  '[{"resource":"GPU","used":"0.00h","remaining":"-1.00h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]'

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
