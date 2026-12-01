#!/bin/bash
# Prints Kaggle weekly GPU quota status from `kaggle quota --format json`.
# Last line is machine-readable: STATUS=OK|THROTTLE|BLOCKED|UNKNOWN [REASON=..]
set -u

LOCAL_KAGGLE="$HOME/.local/bin/kaggle"
if [ -n "${KAGGLE_BIN:-}" ]; then KAGGLE=$KAGGLE_BIN
elif [ -x "$LOCAL_KAGGLE" ]; then KAGGLE=$LOCAL_KAGGLE
else KAGGLE=$(command -v kaggle || echo "$LOCAL_KAGGLE")
fi
JQ=$(command -v jq) || JQ=/usr/bin/jq

KAGGLE_TOKEN=""
if [ -n "${KAGGLE_TOKEN_CMD:-}" ]; then
  KAGGLE_TOKEN=$(sh -c "$KAGGLE_TOKEN_CMD" 2>/dev/null | tr -d '\r\n')
elif [ -n "${KAGGLE_API_TOKEN:-}" ]; then
  KAGGLE_TOKEN=$KAGGLE_API_TOKEN
else
  KAGGLE_TOKEN=$(security find-generic-password -a "${USER:-$(id -un)}" -s kaggle-api-token -w 2>/dev/null | tr -d '\r\n')
fi
unset KAGGLE_API_TOKEN

if [ -z "$KAGGLE_TOKEN" ]; then
  echo "Kaggle usage unavailable (not signed in)."
  echo "STATUS=UNKNOWN REASON=not_signed_in"
  exit 0
fi

out=$(KAGGLE_API_TOKEN="$KAGGLE_TOKEN" "$KAGGLE" quota --format json 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
  if printf '%s\n' "$out" | grep -qiE 'authentication required|sign in|unauthorized|credentials|not signed in'; then
    echo "Kaggle usage unavailable (not signed in)."
    echo "STATUS=UNKNOWN REASON=not_signed_in"
  else
    echo "Kaggle usage unavailable (kaggle exit $rc)."
    echo "STATUS=UNKNOWN REASON=kaggle_failed"
  fi
  exit 0
fi

if [ -z "$out" ]; then
  echo "Kaggle usage unavailable (empty output)."
  echo "STATUS=UNKNOWN REASON=empty_output"
  exit 0
fi

unreadable() {
  echo "Kaggle usage output unreadable."
  echo "STATUS=UNKNOWN REASON=unreadable_usage"
  exit 0
}

# Real shape (kaggle 2.2.5, captured live 2026-12-01):
# [{"resource":"GPU","used":"0.00h","remaining":"30.00h","total":"30.00h","refreshAt":"2026-12-05T00:00:00+00:00"}, {"resource":"TPU",...}]
parsed=$("$JQ" -r '
  def hours:
    if type == "number" then .
    elif type == "string" then
      (capture("^\\s*(?<n>[0-9]+(\\.[0-9]+)?)\\s*(?<u>[hms]?)\\s*$") // null)
      | if . == null then null
        else (.n | tonumber) as $n
          | if .u == "m" then $n / 60 elif .u == "s" then $n / 3600 else $n end
        end
    else null end;
  def fmt: (((. * 100 | round) / 100) | tostring);
  [ .[]? | select(type == "object" and ((.resource // "") | ascii_downcase) == "gpu") ][0]
  | select(. != null)
  | {rem: (.remaining | hours), lim: (.total | hours), refresh: (.refreshAt // "")}
  | select(.rem != null and .rem >= 0)
  | (if .rem < 0.5 then "BLOCKED" elif .rem < 3 then "THROTTLE" else "OK" end) as $status
  | [$status, (.rem | fmt), (if .lim != null then (.lim | fmt) else "-" end), .refresh]
  | @tsv
' <<<"$out" 2>/dev/null) || unreadable

[ -n "$parsed" ] || unreadable

IFS=$'\t' read -r status rem_str lim_str refresh_at <<<"$parsed"
case $status in
  OK|THROTTLE|BLOCKED) ;;
  *) unreadable ;;
esac

if [ "$lim_str" = "-" ]; then
  echo "Kaggle GPU: ${rem_str} h left this week"
else
  echo "Kaggle GPU: ${rem_str} of ${lim_str} h left this week"
fi
[ -n "${refresh_at:-}" ] && echo "  refills at ${refresh_at}"

case $status in
  OK) echo "STATUS=OK" ;;
  THROTTLE) echo "STATUS=THROTTLE REASON=low_gpu_quota" ;;
  BLOCKED) echo "STATUS=BLOCKED REASON=gpu_quota_exhausted" ;;
esac
