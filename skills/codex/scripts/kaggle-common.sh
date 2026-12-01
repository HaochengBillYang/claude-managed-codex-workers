#!/bin/bash
# Shared Kaggle CLI plumbing sourced by kaggle-usage.sh and compute-usage.sh.
# bash 3.2 compatible; works with BSD and GNU tools.

# Resolve KAGGLE and JQ binaries; respects $KAGGLE_BIN override.
kaggle_resolve_bin() {
  local local_kaggle="$HOME/.local/bin/kaggle"
  if [ -n "${KAGGLE_BIN:-}" ]; then
    KAGGLE=$KAGGLE_BIN
  elif [ -x "$local_kaggle" ]; then
    KAGGLE=$local_kaggle
  else
    KAGGLE=$(command -v kaggle || echo "$local_kaggle")
  fi
  if [ -z "${JQ:-}" ]; then
    JQ=$(command -v jq) || JQ=/usr/bin/jq
  fi
}

# Read KAGGLE_TOKEN from KAGGLE_TOKEN_CMD, KAGGLE_API_TOKEN, or macOS keychain,
# then unset KAGGLE_API_TOKEN so it is never left exported in the environment.
kaggle_read_token() {
  KAGGLE_TOKEN=""
  if [ -n "${KAGGLE_TOKEN_CMD:-}" ]; then
    KAGGLE_TOKEN=$(sh -c "$KAGGLE_TOKEN_CMD" 2>/dev/null | tr -d '\r\n')
  elif [ -n "${KAGGLE_API_TOKEN:-}" ]; then
    KAGGLE_TOKEN=$KAGGLE_API_TOKEN
  else
    KAGGLE_TOKEN=$(security find-generic-password -a "${USER:-$(id -un)}" -s kaggle-api-token -w 2>/dev/null | tr -d '\r\n')
  fi
  unset KAGGLE_API_TOKEN
}
