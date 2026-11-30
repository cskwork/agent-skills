#!/usr/bin/env bash
# claude-implement.sh — delegate workspace implementation to Claude Code.
# Usage: claude-implement.sh "<TASK DESCRIPTION>"
#        claude-implement.sh --prompt-file /path/to/brief.md
#        claude-implement.sh -   (reads prompt from stdin)
# Env: CLAUDE_MODEL (default opus), CLAUDE_IMPLEMENT_EFFORT / CLAUDE_EFFORT (default medium),
#      CLAUDE_ADD_DIRS (colon-separated extra --add-dir paths), CLAUDE_SKIP_MCP=1,
#      CLAUDE_IMPLEMENT_TIMEOUT_SECONDS (default 600), CLAUDE_IMPLEMENT_IDLE_SECONDS (default 180).
# Returns: Claude's report on stdout, tool progress/cost/session on stderr.
set -uo pipefail

if [ "$#" -lt 1 ]; then
  echo "usage: $0 '<TASK DESCRIPTION>' | --prompt-file <FILE> | -" >&2
  exit 2
fi

if [ "$1" = "--prompt-file" ]; then
  if [ "$#" -lt 2 ] || [ -d "$2" ] || [ ! -r "$2" ]; then
    echo "usage: $0 --prompt-file <readable-file>" >&2
    exit 2
  fi
  if ! PROMPT=$(cat -- "$2"); then
    echo "[claude-implement] failed to read prompt file: $2" >&2
    exit 2
  fi
elif [ "$1" = "-" ]; then
  if ! PROMPT=$(cat); then
    echo "[claude-implement] failed to read prompt from stdin" >&2
    exit 2
  fi
else
  PROMPT="$*"
fi

if [ -z "$PROMPT" ]; then
  echo "[claude-implement] prompt is empty" >&2
  exit 2
fi

unset CLAUDECODE

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
"$SCRIPT_DIR/preflight-auth.sh" >/dev/null || exit 2
"$SCRIPT_DIR/preflight-shell.sh" >/dev/null || exit $?
source "$SCRIPT_DIR/claude-mcp-tools.sh"

EXTRA_ARGS=()
if [ "${CLAUDE_SKIP_MCP:-0}" = "1" ]; then
  CLAUDE_ALLOWED_TOOLS_ARGS=(--allowedTools "Read Grep Glob Edit Write Bash")
  EXTRA_ARGS+=(--strict-mcp-config)
else
  load_claude_allowed_tools Read Grep Glob Edit Write Bash
fi

if [ -n "${CLAUDE_ADD_DIRS:-}" ]; then
  IFS=':' read -r -a _ADD_DIRS <<<"$CLAUDE_ADD_DIRS"
  for _dir in "${_ADD_DIRS[@]+"${_ADD_DIRS[@]}"}"; do
    [ -n "$_dir" ] && EXTRA_ARGS+=(--add-dir "$_dir")
  done
fi

EFFORT="${CLAUDE_IMPLEMENT_EFFORT:-${CLAUDE_EFFORT:-medium}}"
SYS="Implement the requested task in the current workspace. Inspect before editing, keep changes scoped, and run relevant verification. Do not commit, push, or deploy unless explicitly requested. Report changed files and verification evidence."

# Preserve exported bash function shims (used by offline smoke tests) while still
# isolating every child in its own process group via claude-stream-parse.py --exec.
CLAUDE_CMD=(claude)
if [ "$(type -t claude 2>/dev/null || true)" = "function" ]; then
  CLAUDE_CMD=(bash -c 'claude "$@"' _)
fi

exec python3 "$SCRIPT_DIR/claude-stream-parse.py" \
  --label claude-implement \
  --timeout "${CLAUDE_IMPLEMENT_TIMEOUT_SECONDS:-600}" \
  --idle-timeout "${CLAUDE_IMPLEMENT_IDLE_SECONDS:-180}" \
  --exec -- \
  "${CLAUDE_CMD[@]}" -p --print \
  --verbose \
  --model "${CLAUDE_MODEL:-opus}" \
  --effort "$EFFORT" \
  --permission-mode acceptEdits \
  "${CLAUDE_ALLOWED_TOOLS_ARGS[@]+"${CLAUDE_ALLOWED_TOOLS_ARGS[@]}"}" \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}" \
  --output-format stream-json \
  --include-partial-messages \
  --no-session-persistence \
  --add-dir "$PWD" \
  --append-system-prompt "$SYS" \
  -- "$PROMPT"
