#!/bin/bash
# Tests compute-usage.sh and colab-usage.py with stub kaggle and COLAB_PYTHON binaries.
# Never runs real kaggle, real colab, or macOS keychain. bash 3.2 compatible; works on macOS & Linux.
set -u
set -o pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
COMPUTE=$REPO/skills/codex/scripts/compute-usage.sh
COLAB_PY_SCRIPT=$REPO/skills/codex/scripts/colab-usage.py
TEMP=$(mktemp -d "${TMPDIR:-/tmp}/compute-usage-test.XXXXXX") || exit 1
trap 'rm -rf -- "$TEMP"' EXIT

export HOME="$TEMP/home" TZ=UTC0 LC_ALL=C
unset KAGGLE_BIN KAGGLE_API_TOKEN KAGGLE_TOKEN_CMD COLAB_PYTHON COMPUTE_SOURCE_TIMEOUT
mkdir -p "$HOME" "$TEMP/bin" "$TEMP/stub_pkg/colab_cli" || exit 1

# Failing kaggle on PATH so tests fail loudly if $KAGGLE_BIN is ignored.
cat > "$TEMP/bin/kaggle" <<'EOF'
#!/bin/bash
echo "PATH kaggle should never be called when KAGGLE_BIN is set" >&2
exit 99
EOF
chmod +x "$TEMP/bin/kaggle" || exit 1
export PATH="$TEMP/bin:$PATH"

SECRET_TOKEN="super-secret-kaggle-token-98765"
STUB_KAGGLE="$TEMP/bin/kaggle-stub"
STUB_COLAB_PY="$TEMP/bin/colab-py-stub"

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }

write_kaggle_stub() {
  local json=$1
  cat > "$STUB_KAGGLE" <<EOF
#!/bin/bash
if [ "\${KAGGLE_API_TOKEN:-}" != "$SECRET_TOKEN" ]; then
  echo "Authentication required" >&2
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

write_colab_stub() {
  local json=$1
  cat > "$STUB_COLAB_PY" <<EOF
#!/bin/bash
if [ "\$1" != "-I" ] || [[ \$2 != */colab-usage.py ]]; then
  echo "expected -I .../colab-usage.py, got: \$*" >&2
  exit 2
fi
cat <<'JSON'
$json
JSON
EOF
  chmod +x "$STUB_COLAB_PY"
}

REAL_KAGGLE_JSON='[{"resource":"GPU","used":"0.01h","remaining":"29.99h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"},{"resource":"TPU","used":"0.00h","remaining":"20.00h","total":"20.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]'
REAL_COLAB_ARRAY='[0, 0.08, 1, ["T4"], ["H100","G4","A100","L4"], [4497, 1796216351], ["V5E1"], ["V6E1"]]'

echo '== 1. Happy path with real Kaggle quota shape and Colab array'
write_kaggle_stub "$REAL_KAGGLE_JSON"
write_colab_stub "$REAL_COLAB_ARRAY"
out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
rc=$?
if [ "$rc" -eq 0 ] && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$out"; then
  ok 'exits 0 and emits single valid JSON object'
else
  bad "valid JSON check failed (rc=$rc): $out"
fi

if jq -e '
  (.fetched_at | type == "number" and . > 0)
  and .kaggle.status == "OK"
  and .kaggle.gpu == {used_h: 0.01, remaining_h: 29.99, total_h: 30, refresh_at: "2026-12-05T00:00:00+00:00"}
  and .kaggle.tpu == {used_h: 0, remaining_h: 20, total_h: 20, refresh_at: "2026-12-05T00:00:00+00:00"}
' >/dev/null 2>&1 <<<"$out"; then
  ok 'kaggle gpu/tpu/status parsed accurately'
else
  bad "kaggle parsed output mismatch: $out"
fi

if jq -e '
  .colab == {
    paid_units: 0, rate_per_h: 0.08, active_sessions: 1,
    eligible_gpus: ["T4"], free_quota: 4497, free_refill_at: 1796216351, eligible_tpus: ["V5E1"]
  }
' >/dev/null 2>&1 <<<"$out"; then
  ok 'colab array mapped accurately and ineligible accelerators omitted'
else
  bad "colab parsed output mismatch: $out"
fi

if jq -e '
  (.local.cpus | type == "number" and . >= 1)
  and (.local.load1 | type == "number" and . >= 0)
  and (.local.cpu_pct | type == "number" and . >= 0 and . <= 100)
  and (.local.mem_used_pct | type == "number" and . >= 0 and . <= 100)
  and (.local.cuda | type == "boolean")
' >/dev/null 2>&1 <<<"$out"; then
  ok 'local compute fields present and in range'
else
  bad "local parsed output mismatch: $out"
fi

if [ "$(uname -s)" = "Darwin" ]; then
  if jq -e '.local.cuda == false and .local.note == "Apple GPU, no CUDA"' >/dev/null 2>&1 <<<"$out"; then
    ok 'Darwin local sets cuda=false and Apple GPU note'
  else
    bad "Darwin local note mismatch: $out"
  fi
fi

if [[ $out != *"$SECRET_TOKEN"* ]]; then
  ok 'token does not appear in happy-path output'
else
  bad 'token leaked in happy-path output'
fi

echo '== 2. Kaggle thresholds and units'
write_kaggle_stub '[{"resource":"GPU","used":"1650m","remaining":"2.5h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"}]'
out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
if jq -e '.kaggle.status == "THROTTLE" and .kaggle.gpu.used_h == 27.5 and .kaggle.gpu.remaining_h == 2.5 and (.kaggle | has("tpu") | not)' >/dev/null 2>&1 <<<"$out"; then
  ok 'THROTTLE threshold and minute conversion without TPU'
else
  bad "THROTTLE check failed: $out"
fi

write_kaggle_stub '[{"resource":"GPU","used":"29.75h","remaining":"900s","total":"30.00h"}]'
out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
if jq -e '.kaggle.status == "BLOCKED" and .kaggle.gpu.remaining_h == 0.25' >/dev/null 2>&1 <<<"$out"; then
  ok 'BLOCKED threshold and seconds conversion'
else
  bad "BLOCKED check failed: $out"
fi

echo '== 3. Independent source failures & token secrecy'
# 3a. Kaggle missing token (and stub echoes token on failure to test secrecy)
cat > "$STUB_KAGGLE" <<EOF
#!/bin/bash
echo "Authentication failed for token $SECRET_TOKEN" >&2
exit 1
EOF
chmod +x "$STUB_KAGGLE"
out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="exit 1" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
rc=$?
if [ "$rc" -eq 0 ] && jq -e '(.kaggle.error | type == "string" and length > 0) and .colab.paid_units == 0 and (.local.cpus >= 1)' >/dev/null 2>&1 <<<"$out"; then
  ok 'missing kaggle token fails kaggle only; colab and local intact'
else
  bad "missing kaggle token failed (rc=$rc): $out"
fi

out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
if [ "$?" -eq 0 ] && jq -e '.kaggle.error == "not signed in" and .colab.paid_units == 0' >/dev/null 2>&1 <<<"$out" && [[ $out != *"$SECRET_TOKEN"* ]]; then
  ok 'kaggle auth error produces error object without leaking token'
else
  bad "kaggle auth error or token leak: $out"
fi

# 3b. Colab missing / failing while kaggle and local stay intact
write_kaggle_stub "$REAL_KAGGLE_JSON"
out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$TEMP/bin/nonexistent-python" "$COMPUTE")
rc=$?
if [ "$rc" -eq 0 ] && jq -e '(.colab.error | type == "string" and length > 0) and .kaggle.status == "OK" and (.local.cpus >= 1)' >/dev/null 2>&1 <<<"$out"; then
  ok 'missing COLAB_PYTHON fails colab only; kaggle and local intact'
else
  bad "missing COLAB_PYTHON failed (rc=$rc): $out"
fi

cat > "$STUB_COLAB_PY" <<'EOF'
#!/bin/bash
echo '{"error":"not signed in"}'
EOF
chmod +x "$STUB_COLAB_PY"
out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
if [ "$?" -eq 0 ] && jq -e '.colab.error == "not signed in" and .kaggle.status == "OK" and (.local.cpus >= 1)' >/dev/null 2>&1 <<<"$out"; then
  ok 'colab error object preserved while kaggle and local stay intact'
else
  bad "colab error object failed: $out"
fi

# 3c. Local failure alone (shadow sysctl / uname with failing stubs in isolated PATH)
cat > "$TEMP/bin/uname" <<'EOF'
#!/bin/bash
echo "UnknownOS"
EOF
chmod +x "$TEMP/bin/uname"
write_colab_stub "$REAL_COLAB_ARRAY"
out=$(KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
rc=$?
rm -f "$TEMP/bin/uname"
if [ "$rc" -eq 0 ] && jq -e '(.local.error | type == "string" and length > 0) and .kaggle.status == "OK" and .colab.paid_units == 0' >/dev/null 2>&1 <<<"$out"; then
  ok 'local failure fails local only; kaggle and colab intact'
else
  bad "local failure isolation failed (rc=$rc): $out"
fi

echo '== 4. Hanging sources killed at COMPUTE_SOURCE_TIMEOUT=2'
cat > "$STUB_KAGGLE" <<'EOF'
#!/bin/bash
sleep 30
EOF
chmod +x "$STUB_KAGGLE"
t0=$(date +%s)
out=$(COMPUTE_SOURCE_TIMEOUT=2 KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
rc=$?
elapsed=$(($(date +%s) - t0))
if [ "$rc" -eq 0 ] && [ "$elapsed" -lt 10 ] && jq -e '.kaggle.error == "timed out" and .colab.paid_units == 0 and (.local.cpus >= 1)' >/dev/null 2>&1 <<<"$out"; then
  ok "hanging kaggle killed promptly (${elapsed}s) while colab and local intact"
else
  bad "hanging kaggle failed (rc=$rc, elapsed=${elapsed}s): $out"
fi

write_kaggle_stub "$REAL_KAGGLE_JSON"
cat > "$STUB_COLAB_PY" <<'EOF'
#!/bin/bash
sleep 30
EOF
chmod +x "$STUB_COLAB_PY"
t0=$(date +%s)
out=$(COMPUTE_SOURCE_TIMEOUT=2 KAGGLE_BIN="$STUB_KAGGLE" KAGGLE_TOKEN_CMD="echo $SECRET_TOKEN" COLAB_PYTHON="$STUB_COLAB_PY" "$COMPUTE")
rc=$?
elapsed=$(($(date +%s) - t0))
if [ "$rc" -eq 0 ] && [ "$elapsed" -lt 10 ] && jq -e '.colab.error == "timed out" and .kaggle.status == "OK" and (.local.cpus >= 1)' >/dev/null 2>&1 <<<"$out"; then
  ok "hanging colab killed promptly (${elapsed}s) while kaggle and local intact"
else
  bad "hanging colab failed (rc=$rc, elapsed=${elapsed}s): $out"
fi

echo '== 5. colab-usage.py direct parsing & defensive shape tests'
# A python3 that runs: the Windows Store alias exists on PATH but only prints "Python was not found".
PY3=
for c in python3 python; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c "import sys" >/dev/null 2>&1; then PY3=$c; break; fi
done
if [ -n "$PY3" ]; then
  cat > "$TEMP/stub_pkg/colab_cli/__init__.py" <<'PY'
PY
  cat > "$TEMP/stub_pkg/colab_cli/client.py" <<'PY'
TUN_ENDPOINT = "/tun/m"
PY
  cat > "$TEMP/stub_pkg/colab_cli/common.py" <<'PY'
import os

class _Resp:
    def __init__(self, status_code, text):
        self.status_code = status_code
        self.text = text

class _Session:
    def request(self, method, url, params=None, timeout=None):
        assert method == "GET"
        assert url == "https://colab.research.google.com/tun/m/ccu-info"
        assert params == {"authuser": "0"}
        status = int(os.environ.get("STUB_HTTP_STATUS", "200"))
        body = os.environ.get("STUB_HTTP_BODY", "")
        return _Resp(status, body)

class _Client:
    colab_domain = "https://colab.research.google.com"
    session = _Session()
    def _strip_xssi_prefix(self, text):
        return text[5:] if text.startswith(")]}'\n") else text

class _State:
    @property
    def client(self):
        if os.environ.get("STUB_NO_CLIENT") == "1":
            raise RuntimeError("not authenticated: secret-cookie-xyz")
        return _Client()

state = _State()
PY

  py_out=$(PYTHONPATH="$TEMP/stub_pkg" STUB_HTTP_BODY=$')]}\'\n[0, 0.08, 1, ["T4"], ["H100","G4","A100","L4"], [4497, 1796216351], ["V5E1"], ["V6E1"]]' "$PY3" "$COLAB_PY_SCRIPT")
  if jq -e '.paid_units == 0 and .rate_per_h == 0.08 and .active_sessions == 1 and .eligible_gpus == ["T4"] and .free_quota == 4497 and .free_refill_at == 1796216351 and .eligible_tpus == ["V5E1"]' >/dev/null 2>&1 <<<"$py_out"; then
    ok 'colab-usage.py parses XSSI-prefixed live response shape'
  else
    bad "colab-usage.py live shape parse failed: $py_out"
  fi

  py_out=$(PYTHONPATH="$TEMP/stub_pkg" STUB_HTTP_BODY='[2.5, 0.1, 0, ["T4"], [], "bad", 99]' "$PY3" "$COLAB_PY_SCRIPT")
  if jq -e '.paid_units == 2.5 and .rate_per_h == 0.1 and .active_sessions == 0 and .eligible_gpus == ["T4"] and (has("free_quota") | not) and (has("eligible_tpus") | not)' >/dev/null 2>&1 <<<"$py_out"; then
    ok 'colab-usage.py omits unexpected [5]-[7] shapes while keeping certain fields'
  else
    bad "colab-usage.py defensive parse failed: $py_out"
  fi

  py_out=$(PYTHONPATH="$TEMP/stub_pkg" STUB_HTTP_STATUS=401 STUB_HTTP_BODY='secret-cookie-xyz' "$PY3" "$COLAB_PY_SCRIPT")
  if jq -e '.error == "not signed in"' >/dev/null 2>&1 <<<"$py_out" && [[ $py_out != *"secret-cookie-xyz"* ]]; then
    ok 'colab-usage.py handles HTTP 401 without leaking body'
  else
    bad "colab-usage.py 401 failed: $py_out"
  fi

  py_out=$(PYTHONPATH="$TEMP/stub_pkg" STUB_NO_CLIENT=1 "$PY3" "$COLAB_PY_SCRIPT")
  if jq -e '.error == "not signed in"' >/dev/null 2>&1 <<<"$py_out" && [[ $py_out != *"secret-cookie-xyz"* ]]; then
    ok 'colab-usage.py handles auth error without leaking credentials'
  else
    bad "colab-usage.py auth error failed: $py_out"
  fi

  py_out=$("$PY3" -I "$COLAB_PY_SCRIPT")
  if jq -e '.error == "colab_cli not installed"' >/dev/null 2>&1 <<<"$py_out"; then
    ok 'colab-usage.py handles missing colab_cli under -I'
  else
    bad "colab-usage.py missing colab_cli failed: $py_out"
  fi
else
  ok 'python3 unavailable (skipped direct colab-usage.py unit tests)'
fi

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
