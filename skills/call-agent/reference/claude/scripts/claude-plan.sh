#!/usr/bin/env bash
# claude-plan.sh — delegate a planning task to Claude Code.
# Usage: claude-plan.sh "<TASK DESCRIPTION>"
#        claude-plan.sh --prompt-file /path/to/brief.md
#        claude-plan.sh -   (reads prompt from stdin)
# Env: CLAUDE_MODEL (default opus), CLAUDE_PLAN_EFFORT / CLAUDE_EFFORT (default medium),
#      CLAUDE_ADD_DIRS (colon-separated extra --add-dir paths), CLAUDE_SKIP_MCP=1,
#      CLAUDE_PLAN_TIMEOUT_SECONDS (default 300), CLAUDE_PLAN_IDLE_SECONDS (default 120).
# Returns: the plan markdown on stdout, tool progress/cost/session on stderr.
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
    echo "[claude-plan] failed to read prompt file: $2" >&2
    exit 2
  fi
elif [ "$1" = "-" ]; then
  if ! PROMPT=$(cat); then
    echo "[claude-plan] failed to read prompt from stdin" >&2
    exit 2
  fi
else
  PROMPT="$*"
fi

if [ -z "$PROMPT" ]; then
  echo "[claude-plan] prompt is empty" >&2
  exit 2
fi

unset CLAUDECODE

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
"$SCRIPT_DIR/preflight-auth.sh" >/dev/null || exit 2
source "$SCRIPT_DIR/claude-mcp-tools.sh"

EXTRA_ARGS=()
if [ "${CLAUDE_SKIP_MCP:-0}" = "1" ]; then
  CLAUDE_ALLOWED_TOOLS_ARGS=()
  EXTRA_ARGS+=(--strict-mcp-config)
else
  load_claude_allowed_tools
fi

if [ -n "${CLAUDE_ADD_DIRS:-}" ]; then
  IFS=':' read -r -a _ADD_DIRS <<<"$CLAUDE_ADD_DIRS"
  for _dir in "${_ADD_DIRS[@]+"${_ADD_DIRS[@]}"}"; do
    [ -n "$_dir" ] && EXTRA_ARGS+=(--add-dir "$_dir")
  done
fi

EFFORT="${CLAUDE_PLAN_EFFORT:-${CLAUDE_EFFORT:-medium}}"
SYS="You are a planner. Produce an actionable plan with numbered steps, risks, and acceptance criteria. Do not modify any files. Output as markdown."

CLAUDE_CMD=(claude)
if [ "$(type -t claude 2>/dev/null || true)" = "function" ]; then
  CLAUDE_CMD=(bash -c 'claude "$@"' _)
fi

exec python3 "$SCRIPT_DIR/claude-stream-parse.py" \
  --label claude-plan \
  --timeout "${CLAUDE_PLAN_TIMEOUT_SECONDS:-300}" \
  --idle-timeout "${CLAUDE_PLAN_IDLE_SECONDS:-120}" \
  --exec -- \
  "${CLAUDE_CMD[@]}" -p --print \
  --verbose \
  --model "${CLAUDE_MODEL:-opus}" \
  --effort "$EFFORT" \
  --permission-mode dontAsk \
  --tools Read,Grep,Glob \
  "${CLAUDE_ALLOWED_TOOLS_ARGS[@]+"${CLAUDE_ALLOWED_TOOLS_ARGS[@]}"}" \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}" \
  --output-format stream-json \
  --include-partial-messages \
  --no-session-persistence \
  --add-dir "$PWD" \
  --append-system-prompt "$SYS" \
  -- "$PROMPT"
