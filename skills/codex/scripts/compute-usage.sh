#!/bin/bash
# Collects Kaggle, Colab, and local compute usage as one JSON object on stdout.
# Always exits 0; each source fails independently into {"error": "..."} within COMPUTE_SOURCE_TIMEOUT (25s).
# bash 3.2 compatible; works with BSD and GNU tools.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/portable.sh"   # Windows: jq shim (no-op elsewhere)

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=kaggle-common.sh
. "$SCRIPT_DIR/kaggle-common.sh"

kaggle_resolve_bin

SOURCE_TIMEOUT=${COMPUTE_SOURCE_TIMEOUT:-25}
case $SOURCE_TIMEOUT in
  ''|*[!0-9]*|0) SOURCE_TIMEOUT=25 ;;
esac

WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/compute-usage.XXXXXX") || exit 0
cleanup() {
  rm -rf -- "$WORK_TMP"
}
trap cleanup EXIT

# Run a command with a bash 3.2 timeout watchdog; stdout -> $2, stderr -> $3.
# Returns 124 on timeout, otherwise the command's exit status.
run_with_timeout() {
  local timeout_s=$1 out_file=$2 err_file=$3
  shift 3
  local timeout_flag="$out_file.timedout"
  local target_pid watchdog_pid rc

  rm -f -- "$timeout_flag"
  "$@" > "$out_file" 2> "$err_file" &
  target_pid=$!

  (
    sleep "$timeout_s" &
    sleep_pid=$!
    trap 'kill "$sleep_pid" 2>/dev/null; exit 0' TERM
    wait "$sleep_pid" 2>/dev/null
    if kill -0 "$target_pid" 2>/dev/null; then
      : > "$timeout_flag"
      kill -TERM "$target_pid" 2>/dev/null
      sleep 0.2
      if kill -0 "$target_pid" 2>/dev/null; then
        kill -KILL "$target_pid" 2>/dev/null
      fi
    fi
  ) &
  watchdog_pid=$!

  wait "$target_pid" 2>/dev/null
  rc=$?
  kill -TERM "$watchdog_pid" 2>/dev/null
  wait "$watchdog_pid" 2>/dev/null

  if [ -f "$timeout_flag" ]; then
    rm -f -- "$timeout_flag"
    return 124
  fi
  return "$rc"
}

write_err() {
  local dest=$1 msg=$2
  "$JQ" -cn --arg e "$msg" '{error: $e}' > "$dest" 2>/dev/null || printf '{"error":"failed"}\n' > "$dest"
}

exec_kaggle_quota() {
  KAGGLE_API_TOKEN="$KAGGLE_TOKEN" exec "$KAGGLE" quota --format json
}

collect_kaggle() {
  local dest=$WORK_TMP/kaggle.json
  local out_file=$WORK_TMP/kaggle.out err_file=$WORK_TMP/kaggle.err rc

  kaggle_read_token
  if [ -z "$KAGGLE_TOKEN" ]; then
    write_err "$dest" "not signed in"
    return 0
  fi
  if [ ! -x "$KAGGLE" ] && ! command -v "$KAGGLE" >/dev/null 2>&1; then
    write_err "$dest" "kaggle not installed"
    return 0
  fi

  run_with_timeout "$SOURCE_TIMEOUT" "$out_file" "$err_file" exec_kaggle_quota
  rc=$?
  if [ "$rc" -eq 124 ]; then
    write_err "$dest" "timed out"
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    if grep -qiE 'authentication (required|failed)|sign in|unauthorized|credentials|not signed in' "$out_file" "$err_file" 2>/dev/null; then
      write_err "$dest" "not signed in"
    else
      write_err "$dest" "kaggle exit $rc"
    fi
    return 0
  fi
  if [ ! -s "$out_file" ]; then
    write_err "$dest" "empty output"
    return 0
  fi

  if ! "$JQ" -ce '
    def hours:
      if type == "number" then .
      elif type == "string" then
        (capture("^\\s*(?<n>[0-9]+(\\.[0-9]+)?)\\s*(?<u>[hms]?)\\s*$") // null)
        | if . == null then null
          else (.n | tonumber) as $n
            | if .u == "m" then $n / 60 elif .u == "s" then $n / 3600 else $n end
          end
      else null end;
    def round2: ((. * 100 | round) / 100);
    def parse_win:
      select(type == "object")
      | (.remaining | hours) as $rem
      | (.total | hours) as $tot
      | (.used | hours) as $u
      | select($rem != null and $rem >= 0)
      | (if $u != null then $u elif $tot != null then ($tot - $rem) else null end) as $used
      | {
          used_h: (if $used != null then ($used | round2) else null end),
          remaining_h: ($rem | round2),
          total_h: (if $tot != null then ($tot | round2) else null end),
          refresh_at: (if (.refreshAt | type) == "string" and (.refreshAt | length) > 0 then .refreshAt else null end)
        };
    if type != "array" then error("expected array") else . end
    | ([ .[]? | select(type == "object" and ((.resource // "") | ascii_downcase) == "gpu") | parse_win ][0] // null) as $gpu
    | ([ .[]? | select(type == "object" and ((.resource // "") | ascii_downcase) == "tpu") | parse_win ][0] // null) as $tpu
    | if $gpu == null then error("missing gpu") else . end
    | (if $gpu.remaining_h < 0.5 then "BLOCKED" elif $gpu.remaining_h < 3 then "THROTTLE" else "OK" end) as $status
    | {gpu: $gpu} + (if $tpu != null then {tpu: $tpu} else {} end) + {status: $status}
  ' "$out_file" > "$dest" 2>/dev/null; then
    write_err "$dest" "unreadable usage"
  fi
}

collect_colab() {
  local dest=$WORK_TMP/colab.json
  local out_file=$WORK_TMP/colab.out err_file=$WORK_TMP/colab.err rc
  local colab_py=${COLAB_PYTHON:-"$HOME/.local/share/uv/tools/google-colab-cli/bin/python"}

  if [ ! -x "$colab_py" ] && ! command -v "$colab_py" >/dev/null 2>&1; then
    write_err "$dest" "colab not installed"
    return 0
  fi

  run_with_timeout "$SOURCE_TIMEOUT" "$out_file" "$err_file" "$colab_py" -I "$SCRIPT_DIR/colab-usage.py"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    write_err "$dest" "timed out"
    return 0
  fi
  if [ -s "$out_file" ] && "$JQ" -ce 'select(type == "object")' "$out_file" > "$dest" 2>/dev/null; then
    return 0
  fi
  if [ "$rc" -eq 0 ] && [ -s "$out_file" ] && "$JQ" -ce '
    def is_num: type == "number";
    def is_str_list: type == "array" and all(type == "string");
    if type != "array" or length < 3 or (.[0] | is_num | not) or (.[1] | is_num | not) or (.[2] | is_num | not) then
      error("unexpected shape")
    else
      {paid_units: .[0], rate_per_h: .[1], active_sessions: (.[2] | floor)}
      + (if length > 3 and (.[3] | is_str_list) then {eligible_gpus: .[3]} else {} end)
      + (if length > 5 and (.[5] | type == "array") and (.[5] | length >= 2) then
           (if (.[5][0] | is_num) then {free_quota: .[5][0]} else {} end)
           + (if (.[5][1] | is_num) then {free_refill_at: .[5][1]} else {} end)
         else {} end)
      + (if length > 6 and (.[6] | is_str_list) then {eligible_tpus: .[6]} else {} end)
    end
  ' "$out_file" > "$dest" 2>/dev/null; then
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    write_err "$dest" "colab exit $rc"
  elif [ ! -s "$out_file" ]; then
    write_err "$dest" "empty output"
  else
    write_err "$dest" "unreadable usage"
  fi
}

collect_local() {
  local dest=$WORK_TMP/local.json
  local os_name cpus load_raw load_pct load1 cpu_pct mem_total mem_pct cuda note

  os_name=$(uname -s 2>/dev/null || echo unknown)
  if [ "$os_name" = "Darwin" ]; then
    cpus=$(sysctl -n hw.ncpu 2>/dev/null || echo "")
    load_raw=$(sysctl -n vm.loadavg 2>/dev/null || echo "")
    load1=$(printf '%s\n' "$load_raw" | awk '{for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+(\.[0-9]+)?$/) { print $i; exit }}')
    mem_total=$(sysctl -n hw.memsize 2>/dev/null || echo "")
    mem_pct=$(vm_stat 2>/dev/null | awk -v total="$mem_total" '
      NR == 1 {
        if (match($0, /page size of [0-9]+ bytes/)) {
          s = substr($0, RSTART, RLENGTH)
          gsub(/[^0-9]/, "", s)
          ps = s + 0
        }
      }
      /^Pages active:/ { gsub(/\./, "", $NF); active = $NF + 0 }
      /^Pages wired down:/ { gsub(/\./, "", $NF); wired = $NF + 0 }
      /^Pages occupied by compressor:/ { gsub(/\./, "", $NF); comp = $NF + 0 }
      END {
        if (ps > 0 && total > 0) {
          pct = int((100 * (active + wired + comp) * ps / total) + 0.5)
          if (pct < 0) pct = 0
          if (pct > 100) pct = 100
          print pct
        }
      }
    ')
    cuda=false
    note="Apple GPU, no CUDA"
  elif [ "$os_name" = "Linux" ]; then
    cpus=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo "")
    load1=$(awk '{print $1; exit}' /proc/loadavg 2>/dev/null || echo "")
    mem_pct=$(awk '
      /^MemTotal:/ { total = $2 }
      /^MemAvailable:/ { avail = $2; has_avail = 1 }
      /^MemFree:/ { free = $2 }
      /^Buffers:/ { buf = $2 }
      /^Cached:/ { cached = $2 }
      END {
        if (total > 0) {
          used = has_avail ? (total - avail) : (total - free - buf - cached)
          pct = int((100 * used / total) + 0.5)
          if (pct < 0) pct = 0
          if (pct > 100) pct = 100
          print pct
        }
      }
    ' /proc/meminfo 2>/dev/null)
    if command -v nvidia-smi >/dev/null 2>&1; then
      cuda=true
      note=""
    else
      cuda=false
      note="no CUDA"
    fi
  elif case $os_name in MINGW*|MSYS*|CYGWIN*) true;; *) false;; esac; then
    # Windows (Git Bash): /proc/meminfo is real (RAM used = MemTotal - MemAvailable, or - MemFree when
    # MSYS omits MemAvailable), but /proc/loadavg is always 0, so sample the CPU load percentage
    # instead and express it as a load average (load1 = busy cores). A null average prints nothing,
    # so it stays unavailable instead of becoming 0%; the call is bounded like the other sources.
    cpus=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo "")
    load_pct=$(timeout 15 powershell.exe -NoProfile -NonInteractive -Command \
      '$a = (Get-CimInstance Win32_Processor | Where-Object { $null -ne $_.LoadPercentage } | Measure-Object -Property LoadPercentage -Average).Average; if ($null -ne $a) { [int]$a }' \
      2>/dev/null | tr -d '\r ')
    case $load_pct in ''|*[!0-9]*) load1="";; *) load1=$(awk -v p="$load_pct" -v c="${cpus:-0}" 'BEGIN { printf "%.2f", p * c / 100 }');; esac
    mem_pct=$(awk '
      /^MemTotal:/ { total = $2 }
      /^MemAvailable:/ { avail = $2; has_avail = 1 }
      /^MemFree:/ { free = $2 }
      END {
        if (total > 0) {
          used = has_avail ? (total - avail) : (total - free)
          pct = int((100 * used / total) + 0.5)
          if (pct < 0) pct = 0
          if (pct > 100) pct = 100
          print pct
        }
      }
    ' /proc/meminfo 2>/dev/null)
    if command -v nvidia-smi >/dev/null 2>&1; then
      cuda=true
      note=""
    else
      cuda=false
      note="no CUDA"
    fi
  else
    write_err "$dest" "unsupported os"
    return 0
  fi

  if [ -z "${cpus:-}" ] || [ -z "${load1:-}" ] || [ -z "${mem_pct:-}" ]; then
    write_err "$dest" "local stats unavailable"
    return 0
  fi

  cpu_pct=$(awk -v l="$load1" -v c="$cpus" 'BEGIN {
    if (c <= 0) exit 1
    p = int((100 * l / c) + 0.5)
    if (p < 0) p = 0
    if (p > 100) p = 100
    print p
  }' 2>/dev/null) || { write_err "$dest" "local stats unavailable"; return 0; }

  "$JQ" -cn \
    --argjson cpus "$cpus" \
    --argjson load1 "$load1" \
    --argjson cpu_pct "$cpu_pct" \
    --argjson mem_used_pct "$mem_pct" \
    --argjson cuda "$cuda" \
    --arg note "$note" \
    '{cpus: $cpus, load1: ($load1 * 100 | round / 100), cpu_pct: $cpu_pct, mem_used_pct: $mem_used_pct, cuda: $cuda}
     + (if $note != "" then {note: $note} else {} end)' > "$dest" 2>/dev/null \
    || write_err "$dest" "local stats unavailable"
}

fetched_at=$(date +%s 2>/dev/null || echo 0)

collect_kaggle &
pid_kaggle=$!
collect_colab &
pid_colab=$!
collect_local

wait "$pid_kaggle" 2>/dev/null
wait "$pid_colab" 2>/dev/null

[ -f "$WORK_TMP/kaggle.json" ] || write_err "$WORK_TMP/kaggle.json" "missing output"
[ -f "$WORK_TMP/colab.json" ] || write_err "$WORK_TMP/colab.json" "missing output"
[ -f "$WORK_TMP/local.json" ] || write_err "$WORK_TMP/local.json" "missing output"

"$JQ" -cn \
  --argjson fetched_at "$fetched_at" \
  --slurpfile kaggle "$WORK_TMP/kaggle.json" \
  --slurpfile colab "$WORK_TMP/colab.json" \
  --slurpfile local "$WORK_TMP/local.json" \
  '{fetched_at: $fetched_at, kaggle: $kaggle[0], colab: $colab[0], local: $local[0]}' 2>/dev/null \
  || printf '{"fetched_at":%s,"kaggle":{"error":"format error"},"colab":{"error":"format error"},"local":{"error":"format error"}}\n' "$fetched_at"
exit 0
