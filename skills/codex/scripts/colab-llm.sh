#!/bin/bash
# Usage: colab-llm.sh [--model TAG] [--think] [--timeout SECONDS] <in.jsonl> <out.jsonl>
set -u

MODEL_ARG=
THINK=false
TIMEOUT=1800

usage() {
  printf 'usage: colab-llm.sh [--model TAG] [--think] [--timeout SECONDS] <in.jsonl> <out.jsonl>\n' >&2
}

while [ $# -gt 0 ]; do
  case $1 in
    --model)
      [ $# -ge 2 ] || { printf 'colab-llm: --model requires an argument\n' >&2; usage; exit 2; }
      MODEL_ARG=$2; shift 2 ;;
    --model=*)
      MODEL_ARG=${1#--model=}; shift ;;
    --think)
      THINK=true; shift ;;
    --timeout)
      [ $# -ge 2 ] || { printf 'colab-llm: --timeout requires an argument\n' >&2; usage; exit 2; }
      TIMEOUT=$2; shift 2 ;;
    --timeout=*)
      TIMEOUT=${1#--timeout=}; shift ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift; break ;;
    -*)
      printf 'colab-llm: unknown option %s\n' "$1" >&2; usage; exit 2 ;;
    *)
      break ;;
  esac
done

if [ $# -ne 2 ]; then
  usage
  exit 2
fi

in_file=$1
out_file=$2

case $TIMEOUT in
  ''|*[!0-9]*)
    printf 'colab-llm: invalid --timeout value: %s\n' "$TIMEOUT" >&2
    exit 2 ;;
esac

if [ -n "$MODEL_ARG" ]; then
  MODEL=$MODEL_ARG
elif [ -n "${COLAB_LLM_MODEL:-}" ]; then
  MODEL=$COLAB_LLM_MODEL
else
  MODEL=qwen3:14b
fi

LOCAL_COLAB="$HOME/.local/bin/colab"
if [ -n "${COLAB_BIN:-}" ]; then COLAB=$COLAB_BIN
elif [ -x "$LOCAL_COLAB" ]; then COLAB=$LOCAL_COLAB
else COLAB=$(command -v colab || echo "$LOCAL_COLAB")
fi
JQ=$(command -v jq) || JQ=/usr/bin/jq
RUNS_DIR=${CODEX_RUNS_DIR:-"$HOME/.claude/codex-runs"}
BATCH=${CODEX_BATCH:-adhoc}
RETRY_BASE=${COLAB_LLM_RETRY_WAIT:-60}

# Validate input JSONL before making any Colab call or creating a run record.
if [ ! -f "$in_file" ] || [ ! -r "$in_file" ]; then
  printf 'colab-llm: cannot read input file: %s\n' "$in_file" >&2
  exit 2
fi
if [ ! -s "$in_file" ]; then
  printf 'colab-llm: input file is empty: %s\n' "$in_file" >&2
  exit 2
fi

validation_err=$(
  "$JQ" -Rnr '
    limit(1;
      foreach inputs as $raw (0; . + 1; [., $raw]) |
      .[0] as $ln | .[1] as $raw |
      ($raw | try [fromjson] catch null) as $wrap |
      if $wrap == null then
        "line \($ln): invalid JSON"
      else
        ($wrap[0]) as $obj |
        if ($obj | type) != "object" then
          "line \($ln): expected JSON object"
        elif (($obj | has("id")) | not) or (($obj.id | ((type == "string" and length > 0) or type == "number")) | not) then
          "line \($ln): missing or invalid id"
        elif (($obj | has("prompt")) | not) or (($obj.prompt | type) != "string") or (($obj.prompt | length) == 0) then
          "line \($ln): missing or invalid prompt"
        elif ($obj | has("system")) and ($obj.system != null) and (($obj.system | type) != "string") then
          "line \($ln): invalid system (must be string)"
        else empty end
      end
    )
  ' "$in_file"
) || { printf 'colab-llm: failed to validate %s\n' "$in_file" >&2; exit 2; }

if [ -n "$validation_err" ]; then
  printf 'colab-llm: %s: %s\n' "$in_file" "$validation_err" >&2
  exit 2
fi

prompt_count=$("$JQ" -Rn '[inputs] | length' "$in_file") || exit 2
dup_ids=$("$JQ" -Rnr '[inputs | fromjson | .id | tostring] | group_by(.) | map(select(length > 1) | .[0]) | join(", ")' "$in_file") || exit 2
if [ -n "$dup_ids" ]; then
  printf 'colab-llm: %s: duplicate id(s): %s (answers are matched back by id)\n' "$in_file" "$dup_ids" >&2
  exit 2
fi
if [ "$prompt_count" -eq 0 ]; then
  printf 'colab-llm: input file has no prompts: %s\n' "$in_file" >&2
  exit 2
fi

in_dir=$(cd "$(dirname "$in_file")" && pwd) || exit 1
in_path=$in_dir/${in_file##*/}
out_parent=$(dirname "$out_file")
mkdir -p -- "$out_parent" || exit 1
out_dir=$(cd "$out_parent" && pwd) || exit 1
out_path=$out_dir/${out_file##*/}

name=${in_file##*/}
name=${name%.jsonl}

mkdir -p -- "$RUNS_DIR" || exit 1
timestamp=$(date '+%Y%m%d-%H%M%S %s') || exit 1
id=${timestamp% *}-$$
started_at=${timestamp##* }
record=$RUNS_DIR/$id.json
SESSION="colab-llm-$$"

answered_count=0
FAILURE=

write_record() {
  "$JQ" -n \
    --arg id "$id" --arg name "$name" --arg batch "$BATCH" \
    --arg brief "$in_path" --arg workdir "$in_dir" \
    --arg engine "colab" --arg model "$MODEL" \
    --argjson pid "$$" \
    --arg status "$1" --argjson exit_code "$2" \
    --argjson started_at "$started_at" --argjson ended_at "$3" \
    --arg failure "${FAILURE:-}" \
    --argjson prompts "$prompt_count" --argjson answered "$answered_count" \
    --arg out "$out_path" \
    '{
      $id, $name, $batch, $brief, $workdir, $engine, $model, $pid,
      $status, $exit_code, $started_at, $ended_at,
      failure: (if $failure == "" then null else $failure end),
      $prompts, $answered, $out
    }' > "$record.tmp" && mv -f -- "$record.tmp" "$record"
}

write_final_record() {
  local ended_at
  if ! ended_at=$(date +%s) || ! write_record "$1" "$2" "$ended_at"; then
    printf 'colab-llm: failed to write final record %s (status %s)\n' "$record" "$1" >&2
    exit 1
  fi
}

prune_records() (
  LC_ALL=C
  shopt -s nullglob
  records=("$RUNS_DIR"/*.json)
  excess=$((${#records[@]} - 50))
  for ((i=0; i<excess; i++)); do
    candidate=${records[i]}
    pid=$("$JQ" -r 'select(.status == "running") | .pid |
      select(type == "number" and . > 0 and . <= 2147483647 and . == floor)' \
      "$candidate" 2>/dev/null) || continue
    if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
      continue
    fi
    rm -f -- "$candidate"
  done
)

work_tmp=$(mktemp -d "${TMPDIR:-/tmp}/colab-llm.XXXXXX") || exit 1
child_pid=
session_created=no

stop_session() {
  if [ "$session_created" = yes ]; then
    session_created=no
    COLAB_CLI_REQUEST_TIMEOUT=300 "$COLAB" stop -s "$SESSION" >/dev/null 2>&1 ||
      printf 'colab-llm: could not stop session %s; check `colab sessions` (a leftover session blocks the free GPU)\n' "$SESSION" >&2
  fi
}

cleanup() {
  stop_session
  rm -rf -- "$work_tmp"
}

on_signal() {
  trap '' INT TERM HUP
  if [ -n "$child_pid" ]; then
    local deadline=$((SECONDS + 5))
    kill -TERM "$child_pid" 2>/dev/null
    while kill -0 "$child_pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.1
    done
    if kill -0 "$child_pid" 2>/dev/null; then
      kill -KILL "$child_pid" 2>/dev/null
    fi
    wait "$child_pid" 2>/dev/null
    child_pid=
  fi
  stop_session
  rm -rf -- "$work_tmp"
  FAILURE=killed
  write_final_record killed 130
  prune_records
  exit 130
}

trap cleanup EXIT
trap on_signal INT TERM HUP

run_colab() {
  COLAB_CLI_REQUEST_TIMEOUT=300 "$@" &
  child_pid=$!
  wait "$child_pid"
  local rc=$?
  child_pid=
  return "$rc"
}

write_record running null null
prune_records

# Generate the remote runner script. Config values are serialized safely via jq/literals.
model_json=$("$JQ" -Rn --arg m "$MODEL" '$m') || exit 1
if [ "$THINK" = true ]; then
  think_py=True
else
  think_py=False
fi

# The input travels inside the script and answers come back as marked stdout lines:
# upload/download resolve relative paths against an undocumented base (live run 2026-12-01
# uploaded to a directory the kernel did not run in).
in_b64=$(base64 < "$in_path" | tr -d '\n') || exit 1
remote_py="$work_tmp/remote.py"
cat > "$remote_py" <<EOF
import base64
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request

MODEL = $model_json
THINK = $think_py
IN_B64 = "$in_b64"
MARK = "@@COLAB_LLM_OUT@@"
T0 = time.monotonic()
OLLAMA_URL = "http://127.0.0.1:11434"


def run_streamed(cmd, env=None):
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
        env=env,
    )
    assert proc.stdout is not None
    for line in proc.stdout:
        print(line, end="", flush=True)
    return proc.wait()


def ensure_deps():
    if shutil.which("zstd") is None:
        print("[setup] installing zstd...", flush=True)
        rc = run_streamed(["apt-get", "install", "-y", "-qq", "zstd"])
        if rc != 0:
            run_streamed(["apt-get", "update", "-qq"])
            rc = run_streamed(["apt-get", "install", "-y", "-qq", "zstd"])
        if rc != 0:
            print(f"[setup] failed to install zstd (rc={rc})", file=sys.stderr, flush=True)
            sys.exit(rc)

    print("[setup] installing ollama...", flush=True)
    rc = run_streamed(["sh", "-c", "curl -fsSL https://ollama.com/install.sh | sh"])
    if rc != 0:
        print(f"[setup] ollama install failed (rc={rc})", file=sys.stderr, flush=True)
        sys.exit(rc)


def start_ollama():
    env = os.environ.copy()
    env["OLLAMA_KEEP_ALIVE"] = "30m"
    log_fh = open("ollama-serve.log", "w")
    proc = subprocess.Popen(
        ["ollama", "serve"],
        stdout=log_fh,
        stderr=subprocess.STDOUT,
        env=env,
        start_new_session=True,
    )
    deadline = time.monotonic() + 60.0
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"{OLLAMA_URL}/api/version", timeout=2.0) as resp:
                if resp.status == 200:
                    print("[setup] ollama server ready", flush=True)
                    return proc, log_fh, env
        except Exception:
            pass
        if proc.poll() is not None:
            log_fh.flush()
            print(f"[setup] ollama serve exited early (rc={proc.returncode})", file=sys.stderr, flush=True)
            sys.exit(1)
        time.sleep(0.5)
    print("[setup] timed out waiting for ollama serve", file=sys.stderr, flush=True)
    proc.terminate()
    sys.exit(1)


def chat_once(item):
    messages = []
    if item.get("system"):
        messages.append({"role": "system", "content": item["system"]})
    messages.append({"role": "user", "content": item["prompt"]})
    payload = {
        "model": MODEL,
        "messages": messages,
        "stream": False,
        "think": THINK,
        "options": {"temperature": 0.2, "num_ctx": 8192},
    }
    req = urllib.request.Request(
        f"{OLLAMA_URL}/api/chat",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    t0 = time.monotonic()
    with urllib.request.urlopen(req, timeout=600.0) as resp:
        body = json.loads(resp.read().decode("utf-8"))
    elapsed = round(time.monotonic() - t0, 3)
    msg = body.get("message") or {}
    return {
        "id": item["id"],
        "response": msg.get("content", ""),
        "eval_tokens": int(body.get("eval_count") or 0),
        "seconds": elapsed,
    }


def main():
    ensure_deps()
    serve_proc, log_fh, env = start_ollama()
    try:
        print(f"[setup] pulling {MODEL}...", flush=True)
        rc = run_streamed(["ollama", "pull", MODEL], env=env)
        if rc != 0:
            print(f"[setup] ollama pull {MODEL} failed (rc={rc})", file=sys.stderr, flush=True)
            sys.exit(rc)

        text = base64.b64decode(IN_B64).decode("utf-8")
        items = [json.loads(line) for line in text.splitlines() if line.strip()]

        total = len(items)
        print(f"[setup] ready after {time.monotonic() - T0:.0f}s; {total} prompt(s)", flush=True)
        for idx, item in enumerate(items, 1):
            print(f"[{idx}/{total}] {item['id']} (+{time.monotonic() - T0:.0f}s)", flush=True)
            try:
                result = chat_once(item)
            except Exception as exc:
                result = {"id": item["id"], "error": str(exc)}
            line = json.dumps(result, ensure_ascii=False).encode("utf-8")
            print(MARK + " " + base64.b64encode(line).decode("ascii"), flush=True)
    finally:
        if serve_proc.poll() is None:
            serve_proc.terminate()
            try:
                serve_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                serve_proc.kill()
        log_fh.close()


if __name__ == "__main__":
    main()
EOF

# Allocate a named Colab T4 session, retrying up to 3 times (60s, 120s, 240s).
waits=(1 2 4)
attempt=0
max_retries=3
while :; do
  run_colab "$COLAB" new -s "$SESSION" --gpu T4 > "$work_tmp/new.log" 2>&1
  new_rc=$?
  if [ "$new_rc" -eq 0 ]; then
    session_created=yes
    break
  fi
  # A timed-out `new` may still have created the session on the server (seen live);
  # stop our own named session so it cannot block the free GPU. Never touches others.
  COLAB_CLI_REQUEST_TIMEOUT=300 "$COLAB" stop -s "$SESSION" >/dev/null 2>&1 || true
  if [ "$attempt" -ge "$max_retries" ]; then
    cat "$work_tmp/new.log" >&2
    FAILURE=no_gpu
    write_final_record failed "$new_rc"
    prune_records
    exit "$new_rc"
  fi
  wait_sec=$(( RETRY_BASE * waits[attempt] ))
  attempt=$(( attempt + 1 ))
  printf 'colab-llm: allocation attempt %d failed; retrying in %ds\n' "$attempt" "$wait_sec" >&2
  if [ "$wait_sec" -gt 0 ]; then
    sleep "$wait_sec" &
    child_pid=$!
    wait "$child_pid"
    child_pid=
  fi
done

exec_log="$work_tmp/exec.log"
run_colab "$COLAB" exec -s "$SESSION" -f "$remote_py" --timeout "$TIMEOUT" > "$exec_log" 2>&1
exec_rc=$?
stop_session

# Never trust exec's exit code alone (live: it returned 0 after a remote crash). Collect every
# marked answer, then build the output in input order; an id with no answer becomes an error line.
out_tmp="$work_tmp/out.jsonl"
"$JQ" -Rc 'capture("@@COLAB_LLM_OUT@@ (?<b>[A-Za-z0-9+/=]+)")? | .b | (@base64d | fromjson)?
  | select(type == "object" and has("id"))' "$exec_log" > "$work_tmp/got.jsonl" 2>/dev/null || : > "$work_tmp/got.jsonl"
"$JQ" -Rc --slurpfile got "$work_tmp/got.jsonl" --arg err "no answer: the remote run ended early (colab exec rc=$exec_rc)" '
  fromjson | .id as $id | (first($got[] | select(.id == $id)) // {id: $id, error: $err})' "$in_path" > "$out_tmp" || {
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
}
answered_count=$("$JQ" -s '[.[] | select(has("response") and (has("error") | not))] | length' "$out_tmp") || answered_count=0

# Keep the remote log (setup timing, progress, errors) next to the output for diagnosis.
grep -v '@@COLAB_LLM_OUT@@' "$exec_log" > "$out_path.log" 2>/dev/null || :

if [ "$answered_count" -lt "$prompt_count" ]; then
  printf 'colab-llm: %s of %s prompt(s) answered; last remote output:\n' "$answered_count" "$prompt_count" >&2
  grep -v '@@COLAB_LLM_OUT@@' "$exec_log" | tail -15 >&2
fi

cp -- "$out_tmp" "$out_path.tmp" && mv -f -- "$out_path.tmp" "$out_path" || {
  FAILURE=error
  write_final_record failed 1
  prune_records
  exit 1
}

if [ "$answered_count" -eq "$prompt_count" ]; then
  FAILURE=
  write_final_record done 0
  prune_records
  exit 0
fi

if [ "$answered_count" -gt 0 ]; then
  FAILURE=partial
else
  FAILURE=error
fi
write_final_record failed 1
prune_records
exit 1
