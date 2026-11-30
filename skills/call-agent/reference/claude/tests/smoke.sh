#!/usr/bin/env bash
# claude-call smoke test (this skill runs INSIDE Codex CLI; we test the
# wrapper scripts here, since you can also invoke them from any shell)
set -u

SKILL=claude-call
FAIL=0
note() { printf '[%s] %s\n' "$SKILL" "$*"; }
fail() { printf '[%s] FAIL: %s\n' "$SKILL" "$*" >&2; FAIL=1; }

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# L0 — claude binary present
if command -v claude >/dev/null 2>&1; then
  V=$(claude --version 2>&1 | head -1)
  note "L0 ok: claude $V"
else
  note "L0 skip: claude not on PATH"
  exit 3
fi

# L1 — wrapper scripts syntax-valid + help works
for s in scripts/preflight-auth.sh scripts/preflight-shell.sh scripts/claude-mcp-tools.sh scripts/claude-implement.sh scripts/claude-plan.sh scripts/claude-review.sh; do
  if bash -n "$SCRIPT_DIR/$s"; then
    note "L1a ok: $s syntax"
  else
    fail "L1a: $s syntax error"
  fi
done
if python3 -c 'import ast, pathlib; ast.parse(pathlib.Path(__import__("sys").argv[1]).read_text())' "$SCRIPT_DIR/scripts/claude-review-stream.py" \
   && python3 -c 'import ast, pathlib; ast.parse(pathlib.Path(__import__("sys").argv[1]).read_text())' "$SCRIPT_DIR/scripts/claude-stream-parse.py"; then
  note "L1a ok: scripts/claude-review-stream.py & claude-stream-parse.py syntax"
else
  fail "L1a: python stream script syntax error"
fi
if claude --help >/dev/null 2>&1; then
  note "L1b ok: claude --help"
else
  fail "L1b: claude --help failed"
fi

if grep -Eq 'dangerously-skip-permissions|bypassPermissions' \
  "$SCRIPT_DIR/scripts/claude-implement.sh" "$SCRIPT_DIR/scripts/preflight-shell.sh"; then
  fail "L1d: Claude write path weakens permission checks"
else
  note "L1d ok: Claude write path keeps permission checks"
fi

if grep -q -- '--max-budget-usd 0.05' "$SCRIPT_DIR/scripts/preflight-shell.sh"; then
  note "L1e ok: shell probe cost capped"
else
  fail "L1e: shell probe needs a cost cap"
fi

if grep -q -- '--safe-mode' "$SCRIPT_DIR/scripts/preflight-shell.sh" \
  && grep -q -- '--tools Bash' "$SCRIPT_DIR/scripts/preflight-shell.sh" \
  && grep -q -- '--max-turns 4' "$SCRIPT_DIR/scripts/preflight-shell.sh"; then
  note "L1f ok: shell probe context minimized"
else
  fail "L1f: shell probe must isolate configuration and tools"
fi

if grep -q -- 'CLAUDE_PROBE_MODEL:-haiku' "$SCRIPT_DIR/scripts/preflight-shell.sh"; then
  note "L1k ok: shell probe model honors CLAUDE_PROBE_MODEL"
else
  fail "L1k: shell probe model must stay overridable via CLAUDE_PROBE_MODEL"
fi

# L1g — planning and implementation allow configured MCP servers, with a safe fallback.
# Review intentionally has no MCP surface and is covered by the offline stream harness.
MCP_TEST_LOG=$(mktemp "${TMPDIR:-/tmp}/claude-mcp-test.XXXXXX")
claude() {
  if [ "${1:-}" = "auth" ] && [ "${2:-}" = "status" ]; then
    printf '%s\n' '{"loggedIn":true,"authMethod":"test"}'
    return 0
  fi
  if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "list" ]; then
    [ "${CLAUDE_MCP_LIST_FAIL:-0}" = "1" ] && return 1
    printf '%s\n' \
      'Checking MCP server health…' \
      '' \
      'team server: https://example.test/mcp - ✔ Connected' \
      'claude.ai Figma: https://figma.example.test/mcp - ✔ Connected' \
      '한글.server: npx unicode-mcp - ✔ Connected' \
      'plugin:demo:tools: npx demo-mcp - ✘ Failed to connect'
    return 0
  fi

  case " $* " in
    *" --model "*)
      case " $* " in
        *" --max-turns "*) ;; # shell probe: not the delegated call
        *)
          for arg in "$@"; do
            printf 'ARG=%s\n' "$arg" >>"$MCP_TEST_LOG"
          done
          ;;
      esac
      ;;
  esac
  case " $* " in
    *" Run pwd with Bash. "*) printf '%s\n' '{"result":"SHELL_OK"}' ;;
    *) printf '%s\n' '{"result":"OK"}' ;;
  esac
}
export -f claude
export MCP_TEST_LOG

check_mcp_wrapper() {
  local wrapper=$1 expected=$2 list_fail=$3 expected_mode=$4 expected_tools=$5
  : >"$MCP_TEST_LOG"
  if env -u CLAUDE_SKIP_MCP -u CLAUDE_ADD_DIRS -u CLAUDE_EFFORT -u CLAUDE_IMPLEMENT_EFFORT -u CLAUDE_PLAN_EFFORT \
     LC_ALL=C CLAUDE_MCP_LIST_FAIL="$list_fail" "$SCRIPT_DIR/scripts/$wrapper" test >/dev/null 2>&1; then
    :
  else
    fail "L1g: $wrapper must still call Claude when MCP discovery fails"
    return
  fi

  if [ -n "$expected" ]; then
    if grep -Fqx -- "ARG=$expected" "$MCP_TEST_LOG"; then
      :
    else
      fail "L1g: $wrapper allowed tools mismatch (list_fail=$list_fail)"
      return
    fi
  elif grep -Fqx -- 'ARG=--allowedTools' "$MCP_TEST_LOG"; then
    fail "L1g: $wrapper must omit an empty allowed-tools flag"
    return
  fi

  if ! grep -Fqx -- "ARG=$expected_mode" "$MCP_TEST_LOG"; then
    fail "L1g: $wrapper permission mode must be $expected_mode"
    return
  fi
  if [ -n "$expected_tools" ]; then
    if ! grep -Fqx -- 'ARG=--tools' "$MCP_TEST_LOG" \
      || ! grep -Fqx -- "ARG=$expected_tools" "$MCP_TEST_LOG"; then
      fail "L1g: $wrapper built-in tool surface must be $expected_tools"
      return
    fi
  elif grep -Fqx -- 'ARG=--tools' "$MCP_TEST_LOG"; then
    fail "L1g: $wrapper must preserve its existing built-in tool surface"
    return
  fi

  if [ "$list_fail" = "0" ]; then
    note "L1g ok: $wrapper allows each configured MCP server"
  elif grep -Fq -- 'mcp__' "$MCP_TEST_LOG"; then
    fail "L1g: $wrapper must not invent MCP permissions after discovery failure"
  else
    note "L1g ok: $wrapper preserves its prior call after MCP discovery failure"
  fi
}

check_mcp_wrapper claude-plan.sh \
  'mcp__team_server mcp__claude_ai_Figma mcp_____server mcp__plugin_demo_tools' \
  0 dontAsk 'Read,Grep,Glob'
check_mcp_wrapper claude-implement.sh \
  'Read Grep Glob Edit Write Bash mcp__team_server mcp__claude_ai_Figma mcp_____server mcp__plugin_demo_tools' \
  0 acceptEdits ''
check_mcp_wrapper claude-plan.sh '' 1 dontAsk 'Read,Grep,Glob'
check_mcp_wrapper claude-implement.sh \
  'Read Grep Glob Edit Write Bash' 1 acceptEdits ''

# L1j — model selection is flexible: CLAUDE_MODEL overrides the opus default.
: >"$MCP_TEST_LOG"
if CLAUDE_MODEL=fable "$SCRIPT_DIR/scripts/claude-plan.sh" test >/dev/null 2>&1 \
   && grep -Fqx -- 'ARG=--model' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=fable' "$MCP_TEST_LOG"; then
  note "L1j ok: CLAUDE_MODEL overrides the default model"
else
  fail "L1j: CLAUDE_MODEL override not honored"
fi
if CLAUDE_MODEL=sonnet "$SCRIPT_DIR/scripts/claude-implement.sh" test >/dev/null 2>&1 \
   && grep -Fqx -- 'ARG=sonnet' "$MCP_TEST_LOG"; then
  note "L1j ok: CLAUDE_MODEL overrides the implement model"
else
  fail "L1j: CLAUDE_MODEL override not honored by claude-implement.sh"
fi

# L1l — effort defaults to medium, honors CLAUDE_EFFORT and per-wrapper overrides,
#       plus --prompt-file, stdin '-', CLAUDE_ADD_DIRS, CLAUDE_SKIP_MCP=1, and '--' prompt guard.
: >"$MCP_TEST_LOG"
if env -u CLAUDE_EFFORT -u CLAUDE_IMPLEMENT_EFFORT -u CLAUDE_PLAN_EFFORT -u CLAUDE_SKIP_MCP -u CLAUDE_ADD_DIRS \
   "$SCRIPT_DIR/scripts/claude-implement.sh" test >/dev/null 2>&1 \
   && grep -Fqx -- 'ARG=--effort' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=medium' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=--' "$MCP_TEST_LOG"; then
  note "L1l ok: claude-implement.sh defaults effort to medium and separates prompt with --"
else
  fail "L1l: claude-implement.sh default effort or -- separator check failed"
fi
: >"$MCP_TEST_LOG"
if CLAUDE_EFFORT=low CLAUDE_IMPLEMENT_EFFORT=high CLAUDE_SKIP_MCP=1 CLAUDE_ADD_DIRS="/tmp/a:/tmp/b" \
   "$SCRIPT_DIR/scripts/claude-implement.sh" - <<<'--- leading dash brief' >/dev/null 2>&1 \
   && grep -Fqx -- 'ARG=high' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=--strict-mcp-config' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=/tmp/a' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=/tmp/b' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=--- leading dash brief' "$MCP_TEST_LOG"; then
  note "L1l ok: claude-implement.sh honors effort override, stdin '-', CLAUDE_SKIP_MCP, CLAUDE_ADD_DIRS, leading-dash prompt"
else
  fail "L1l: claude-implement.sh flags/env mismatch"
fi
BRIEF_TMP=$(mktemp "${TMPDIR:-/tmp}/claude-brief-test.XXXXXX")
printf 'prompt from file\nline 2\n' >"$BRIEF_TMP"
: >"$MCP_TEST_LOG"
if CLAUDE_PLAN_EFFORT=low "$SCRIPT_DIR/scripts/claude-plan.sh" --prompt-file "$BRIEF_TMP" >/dev/null 2>&1 \
   && grep -Fqx -- 'ARG=low' "$MCP_TEST_LOG" \
   && grep -Fqx -- 'ARG=prompt from file' "$MCP_TEST_LOG"; then
  note "L1l ok: claude-plan.sh honors --prompt-file and CLAUDE_PLAN_EFFORT"
else
  fail "L1l: claude-plan.sh --prompt-file or CLAUDE_PLAN_EFFORT failed"
fi
rm -f "$BRIEF_TMP"
if "$SCRIPT_DIR/scripts/claude-implement.sh" --prompt-file /tmp >/dev/null 2>&1; then
  fail "L1l: claude-implement.sh must reject directory passed to --prompt-file"
else
  note "L1l ok: --prompt-file rejects directory before preflight"
fi
if LC_ALL=C CLAUDE_ADD_DIRS=$'\n' /bin/bash "$SCRIPT_DIR/scripts/claude-plan.sh" test >/dev/null 2>&1; then
  note "L1l ok: Bash 3.2 handles empty/newline CLAUDE_ADD_DIRS cleanly"
else
  fail "L1l: Bash 3.2 crashed on newline CLAUDE_ADD_DIRS"
fi
: >"$MCP_TEST_LOG"

# L1m — streaming parser: tool progress dedup, UTF-8 8KB split safety, idle stall (exit 3), hard timeout (exit 124), --exec process-group cleanup
if printf '{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"t1","name":"Edit"}}}\n{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Edit"}]}}\n{"type":"result","subtype":"success","result":"DONE","session_id":"s1","total_cost_usd":0.02}\n' \
   | python3 "$SCRIPT_DIR/scripts/claude-stream-parse.py" --label test-stream --timeout 5 --idle-timeout 5 >"$MCP_TEST_LOG" 2>"$MCP_TEST_LOG.err" \
   && grep -Fqx -- 'DONE' "$MCP_TEST_LOG" \
   && [ "$(grep -Fc -- '[test-stream] tool=Edit' "$MCP_TEST_LOG.err")" -eq 1 ] \
   && grep -Fq -- '[test-stream] cost=$0.0200 session=s1' "$MCP_TEST_LOG.err"; then
  note "L1m ok: stream parser deduplicates tool progress, prints cost and result"
else
  fail "L1m: stream parser failed normal stream-json"
fi
if python3 -c 'import json, sys; pad = "a" * 8139; payload = (json.dumps({"type":"result","subtype":"success","result": pad + "한글테스트"}, ensure_ascii=False) + "\n").encode("utf-8"); assert payload[8191] == 0xed; sys.stdout.buffer.write(payload)' \
   | python3 "$SCRIPT_DIR/scripts/claude-stream-parse.py" --label test-utf8 --timeout 5 --idle-timeout 5 >"$MCP_TEST_LOG" 2>/dev/null \
   && python3 -c 'import pathlib, sys; txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"); assert "한글테스트" in txt and "\ufffd" not in txt' "$MCP_TEST_LOG"; then
  note "L1m ok: stream parser preserves multi-byte UTF-8 across exact 8192-byte boundary"
else
  fail "L1m: stream parser corrupted UTF-8 across exact 8192-byte boundary"
fi
if python3 -c 'import json, sys; sys.stdout.write(json.dumps({"type":"result","subtype":"success","result":"line1\u2028line2\u2029line3"}, ensure_ascii=False) + "\n")' \
   | python3 "$SCRIPT_DIR/scripts/claude-stream-parse.py" --label test-u2028 --timeout 5 --idle-timeout 5 >"$MCP_TEST_LOG" 2>/dev/null \
   && python3 -c 'import pathlib, sys; txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"); assert txt == "line1\u2028line2\u2029line3\n"' "$MCP_TEST_LOG"; then
  note "L1m ok: stream parser preserves U+2028/U+2029 inside NDJSON strings"
else
  fail "L1m: stream parser split NDJSON on U+2028/U+2029"
fi
if python3 "$SCRIPT_DIR/scripts/claude-stream-parse.py" --label test-eof-race --timeout 10 --idle-timeout 10 --exec -- \
   python3 -c 'import os, sys, time; sys.stdout.write("{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"EOF_RACE_OK\"}\n"); sys.stdout.flush(); os.close(1); time.sleep(0.05)' >"$MCP_TEST_LOG" 2>/dev/null \
   && grep -Fqx -- 'EOF_RACE_OK' "$MCP_TEST_LOG"; then
  note "L1m ok: stream parser waits cleanly on stdout EOF before child exit"
else
  fail "L1m: stream parser terminated child prematurely on stdout EOF"
fi
python3 "$SCRIPT_DIR/scripts/claude-stream-parse.py" --label test-stall --timeout 10 --idle-timeout 1 --exec -- python3 -c 'import time; time.sleep(10)' >/dev/null 2>"$MCP_TEST_LOG.err"
STALL_RC=$?
if [ "$STALL_RC" -eq 3 ] && grep -Fq -- 'stalled idle=' "$MCP_TEST_LOG.err"; then
  note "L1m ok: stream parser --exec detects idle stall and terminates child (exit 3)"
else
  fail "L1m: expected idle stall exit 3, got $STALL_RC"
fi
python3 "$SCRIPT_DIR/scripts/claude-stream-parse.py" --label test-to --timeout 1 --idle-timeout 10 --exec -- python3 -c 'import time; time.sleep(10)' >/dev/null 2>"$MCP_TEST_LOG.err"
TO_RC=$?
if [ "$TO_RC" -eq 124 ] && grep -Fq -- 'timeout after 1s' "$MCP_TEST_LOG.err"; then
  note "L1m ok: stream parser --exec enforces hard timeout (exit 124)"
else
  fail "L1m: expected hard timeout exit 124, got $TO_RC"
fi
rm -f "$MCP_TEST_LOG.err"
: >"$MCP_TEST_LOG"

BASH32_NORMALIZED=$(LC_ALL=C /bin/bash -c '
claude() {
  printf "%s\n" "한글.server: npx unicode-mcp - ✔ Connected"
}
source "$1"
load_claude_allowed_tools
printf "%s\n" "${CLAUDE_ALLOWED_TOOLS_ARGS[*]}"
' _ "$SCRIPT_DIR/scripts/claude-mcp-tools.sh")
if [ "$BASH32_NORMALIZED" = '--allowedTools mcp_____server' ]; then
  note "L1h ok: macOS Bash 3.2 C locale matches Claude's Unicode normalization"
else
  fail "L1h: macOS Bash 3.2 C-locale normalization mismatch: $BASH32_NORMALIZED"
fi

unset -f claude
rm -f "$MCP_TEST_LOG"

if python3 "$SCRIPT_DIR/tests/test-review-stream.py" "$SCRIPT_DIR/scripts/claude-review-stream.py"; then
  note "L1i ok: bounded review stream harness"
else
  fail "L1i: bounded review stream harness"
fi

# L1c — preflight runs (may exit 2 if no auth; that's the "warn" path)
if "$SCRIPT_DIR/scripts/preflight-auth.sh" >/dev/null 2>&1; then
  note "L1c ok: preflight passed (auth present)"
  HAVE_AUTH=1
else
  note "L1c warn: preflight reports no auth — run \`claude auth login\`"
  HAVE_AUTH=0
fi

# L2s — shell-capability probe (small model call)
if [ "${RUN_L2_SHELL:-0}" = "1" ] && [ "$HAVE_AUTH" = "1" ]; then
  if "$SCRIPT_DIR/scripts/preflight-shell.sh"; then
    note "L2s ok: shell capability"
  else
    fail "L2s: shell capability unavailable"
  fi
fi

# L2 — actual claude -p round-trip
if [ "${RUN_L2:-0}" = "1" ] && [ "$HAVE_AUTH" = "1" ]; then
  OUT=$(claude -p --print \
          --output-format json \
          --no-session-persistence \
          "Reply with exactly: OK" 2>/dev/null \
        | python3 -c 'import sys,json
d=json.load(sys.stdin)
if isinstance(d,list): d=next((x for x in d if isinstance(x,dict) and x.get("type")=="result"),{})
print(d.get("result",""))' \
        | tr -d '[:space:]')
  if echo "$OUT" | grep -qi 'ok'; then
    note "L2 ok: round-trip"
  else
    fail "L2: unexpected response: $OUT"
  fi
fi

# L2m — review deliberately has no MCP surface. The offline L1i harness proves the
# strict tool boundary without spending credits or invoking a configured server.
if [ "${RUN_L3_MCP:-0}" = "1" ]; then
  note "L2m skip: review is intentionally MCP-free"
fi

# L3 — plan & review wrappers
if [ "${RUN_L3:-0}" = "1" ] && [ "$HAVE_AUTH" = "1" ]; then
  if "$SCRIPT_DIR/scripts/claude-plan.sh" "Plan a one-line hello-world script. One step only." >/tmp/claude-plan-test.txt 2>/dev/null \
     && [ -s /tmp/claude-plan-test.txt ]; then
    note "L3a ok: claude-plan.sh"
  else
    fail "L3a: claude-plan.sh failed"
  fi
  rm -f /tmp/claude-plan-test.txt
fi

exit "$FAIL"
