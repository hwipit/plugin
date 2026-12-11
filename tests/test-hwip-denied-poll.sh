#!/usr/bin/env bash
# After auto mode blocks a REPL script, the paired Poll would wait on nothing
# until just before the prompt cache expires. hooks/hwip-denied-poll.sh denies
# that one Poll so the model asks the user instead.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS="$SCRIPT_DIR/../hooks"
PLUGIN_JSON="$SCRIPT_DIR/../.claude-plugin/plugin.json"
command -v jq >/dev/null || { echo "jq required" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STATE="$WORK/state/hwip"
PROJECT_DIR="$WORK/project"
mkdir -p "$WORK/stub" "$WORK/home" "$STATE" "$PROJECT_DIR"
HASH=$(printf '%s' "$PROJECT_DIR" | cksum | cut -d' ' -f1)

PASS=0; FAIL=0; TOTAL=0
assert() {
    local desc="$1"; shift
    TOTAL=$((TOTAL + 1))
    if "$@"; then echo "  ✓ $desc"; PASS=$((PASS + 1)); else echo "  ✗ $desc"; FAIL=$((FAIL + 1)); fi
}
assert_not() {
    local desc="$1"; shift
    TOTAL=$((TOTAL + 1))
    if ! "$@"; then echo "  ✓ $desc"; PASS=$((PASS + 1)); else echo "  ✗ $desc"; FAIL=$((FAIL + 1)); fi
}
finish() {
    echo
    echo "Total: $TOTAL  |  Passed: $PASS  |  Failed: $FAIL"
    [ "$FAIL" -eq 0 ]
}

printf '#!/bin/bash\n' > "$WORK/stub/hwip"
chmod +x "$WORK/stub/hwip"

hook() {  # <script> <input> [env…]
    local script="$1" input="$2"; shift 2
    printf '%s' "$input" \
      | env HOME="$WORK/home" CLAUDE_PROJECT_DIR="$PROJECT_DIR" PATH="$WORK/stub:$PATH" \
        XDG_STATE_HOME="$WORK/state" "$@" bash "$HOOKS/$script" 2>/dev/null
}
deny_repl() {  # [session] [agent]
    hook hwip-denied.sh "$(jq -cn --arg s "${1:-sess-a}" --arg a "${2:-}" \
        '{hook_event_name:"PermissionDenied", tool_name:"REPL", session_id:$s, tool_input:{code:"1"}} + (if $a == "" then {} else {agent_id:$a} end)')" >/dev/null
}
poll() {  # [session] [agent] [env…]
    local s="${1:-sess-a}" a="${2:-}"; shift; [ $# -gt 0 ] && shift
    OUT=$(hook hwip-denied-poll.sh "$(jq -cn --arg s "$s" --arg a "$a" \
        '{hook_event_name:"PreToolUse", tool_name:"Poll", session_id:$s, tool_input:{}} + (if $a == "" then {} else {agent_id:$a} end)')" "$@")
}
denied() { [ "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)" = deny ]; }
asks_user() { [[ $OUT == *AskUserQuestion* ]]; }
silent() { [ -z "$OUT" ]; }
reset() { rm -rf "$STATE/denied" "$STATE"/muted-*; }

echo "[wired on Poll]"
assert "plugin.json PreToolUse Poll" \
    test "$(jq -r '.hooks.PreToolUse[] | select(.hooks[].command | contains("hwip-denied-poll.sh")) | .matcher' "$PLUGIN_JSON")" = 'Poll|REPL'

echo "[one deny per denial]"
poll
assert "no denial: silent"      silent
deny_repl
poll
assert "denies the Poll"        denied
assert "tells the model to ask" asks_user
poll
assert "only once"              silent

echo "[the next script drops a mark no Poll took]"
reset; deny_repl
OUT=$(hook hwip-denied-poll.sh '{"hook_event_name":"PreToolUse","tool_name":"REPL","session_id":"sess-a","tool_input":{"code":"1"}}')
assert "the REPL call: silent"  silent
poll
assert "later Poll: silent"     silent

echo "[another session or agent is untouched]"
reset; deny_repl sess-a
poll sess-b
assert "other session: silent"  silent
poll sess-a agent-1
assert "subagent: silent"       silent
reset; deny_repl sess-a agent-1
poll sess-a
assert "parent: silent"         silent
poll sess-a agent-1
assert "the denied agent"       denied
assert_not "no question tool"   asks_user

echo "[off switches]"
reset; deny_repl
poll sess-a '' HWIP_DENIED_POLL=0
assert "HWIP_DENIED_POLL=0"     silent
reset; deny_repl; : > "$STATE/muted-$HASH"
poll
assert "muted"                  silent
reset; deny_repl
printf '%s\n' $(( $(date +%s) - 400 )) > "$STATE/denied/sess-a"
poll
assert "older than 5 minutes"   silent
reset; deny_repl '../x'
poll '../x'
assert "unsafe session id"      silent

finish
