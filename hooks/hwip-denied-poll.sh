#!/usr/bin/env bash
# PreToolUse(Poll) hook — Code Mode sends REPL and Poll in one response. When
# auto mode blocks the script, that Poll has nothing to wait for and still
# waits until just before the prompt cache expires (about 11 minutes, seen
# 2026-12-11), while the user hears nothing from the session. This denies that
# one Poll, so the model asks the user instead.
#
# The mark is written by hwip-denied.sh (PermissionDenied) and taken here once,
# by the same session and agent, within 5 minutes. Off: HWIP_DENIED_POLL=0, or
# a muted project. Anything else — no decision.

INPUT=$(cat)

# Every Poll runs this: with no mark at all, stop before spawning anything.
marks=("${XDG_STATE_HOME:-$HOME/.local/state}/hwip/denied"/*)
[ -f "${marks[0]}" ] || exit 0

[ "${HWIP_DENIED_POLL:-}" = 0 ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

. "$(dirname "${BASH_SOURCE[0]}")/gate.sh"

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
PROJECT_HASH=$(printf '%s' "$PROJECT_DIR" | cksum)
PROJECT_HASH=${PROJECT_HASH%% *}
hwip_state_present muted "$PROJECT_HASH" >/dev/null && exit 0

SESSION_ID=$(hwip_session_id "$INPUT")
[ -n "$SESSION_ID" ] || exit 0
MARK=$(hwip_denied_mark "$SESSION_ID" "$(hwip_agent_id "$INPUT")")
[ -f "$MARK" ] || exit 0
read -r STAMP < "$MARK" 2>/dev/null
rm -f "$MARK"
hwip_stamp_fresh "$STAMP" 300 || exit 0

hwip_hook_decision deny "Auto mode blocked the REPL script before it ran, so this Poll may be waiting on nothing. Do not wait, retry the script or work around the block: tell the user now what was blocked and the reason auto mode gave, and ask whether to run it (AskUserQuestion, or hwip_ask when this session is in sticky REMOTE mode). If other scripts you dispatched are still running, Poll again after asking."
exit 0
