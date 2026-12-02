#!/bin/bash
# Sourced by the skill scripts: `. "$(dirname "$0")/portable.sh"`. No-op on macOS and Linux.
# On Windows (Git Bash / MSYS) it defines a `jq` function that
#   - finds winget's jq.exe even when its Links alias is not on PATH (plugin-launched shells);
#     MSYS still converts POSIX path arguments such as /tmp/x to C:/... for jq.exe, which it needs
#     to open files, so values stored through --arg come out in native C:/ form, matching
#     the run records written by codex-run.sh;
#   - strips the CR that jq.exe adds to every line, keeping jq's own exit status.
# Scripts that do JQ=$(command -v jq) after sourcing this get "jq", i.e. this function.
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*)
    __portable_jq=$(command -v jq 2>/dev/null || command -v jq.exe 2>/dev/null || true)
    if [ -z "$__portable_jq" ] && [ -n "${LOCALAPPDATA:-}" ]; then
      __portable_jq=$(ls "$LOCALAPPDATA"/Microsoft/WinGet/Packages/jqlang.jq_*/jq.exe 2>/dev/null | head -1)
    fi
    if [ -n "$__portable_jq" ]; then
      jq() { "$__portable_jq" "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; }
    fi
    ;;
esac
