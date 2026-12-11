#!/usr/bin/env bash
# PermissionDenied(Bash, REPL) hook — when auto mode blocks a command, tell the
# user. While they are away or driving the session from their phone, ask the
# phone whether to run a Bash command anyway; otherwise (and for every REPL
# script) send a high-priority notify.
#
# WHY. Auto mode's classifier takes only what the user typed as consent. It
# strips tool results from what it reads (code.claude.com/docs/en/permission-
# modes), so a "merge it" tapped on a `hwip_ask` never reaches it: the merge the
# user asked for on the phone is judged as the agent's own idea and blocked. A
# hook's `classifierContext` does not help either — the docs say a note from a
# settings or plugin hook "never establishes user intent".
#
# HOW. A PermissionDenied hook cannot reverse a denial; `retry: true` only tells
# the model it may try again. So on Approve this hook records the sha256 of the
# exact command for one use (gate.sh `hwip_approve_once_put`, 10 minutes) and
# answers `retry`. The retry runs hwip-approve.sh first, which takes that record
# and answers `allow` — and a PreToolUse allow decides the call before the
# classifier sees it (measured 2026-11-21, Claude Code 2.1.330). A retry with
# other text passes too when it is the session's next call within the retry
# window (gate.sh `HWIP_APPROVE_RETRY_SEC`): the model seldom resends the
# command byte for byte. Later than that, a changed command is judged afresh.
#
# WHEN. Not at the terminal: a user there re-authorizes by typing, and a phone
# round trip would stall the session for no one — but they may not be looking,
# so the denial still reaches the phone as a notify. Anything but Run it → the
# denial stands.
#
# OUTAGE. When the classifier itself is down ("Classifier unavailable"), auto
# mode blocks every call until it recovers — no judgement the user could
# overrule, and one push per blocked call flooded the phone (2026-12-11: two
# sessions, a high notify per command). Such a denial asks nothing and sends one
# notify per machine per HWIP_DENIED_OUTAGE_SEC; the session retries on its own.
#
# REPL (Code Mode: the classifier judges the whole script) gets no Run it. A
# PreToolUse allow on REPL does not take the decision from the classifier
# (measured 2026-12-11, Claude Code 2.1.332: the transcript still records
# `reasonType: classifier`), so the button could not keep its promise. The
# denial is also marked for hwip-denied-poll.sh.

# Drain stdin before any exit: returning while Claude Code is still writing the
# hook input leaves the writer to take a SIGPIPE.
INPUT=$(cat)

command -v jq >/dev/null 2>&1 || exit 0

. "$(dirname "${BASH_SOURCE[0]}")/gate.sh"

# What `hwip ask` waits for a human, and the cap on the whole CLI run inside
# plugin.json's 120s — the same bounds, and reasoning, as hwip-approve.sh.
HWIP_DENIED_DEADLINE_SEC=75
HWIP_DENIED_CLI_CAP_SEC=100
# The model is held while the notify runs, so it gets far less than an ask.
HWIP_DENIED_NOTIFY_CAP_SEC=15
HWIP_DENIED_NOTIFY_CHARS=600
# One outage notify per machine in this window (OUTAGE above).
HWIP_DENIED_OUTAGE_SEC=600

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
# `printf '%s'`, NOT a here-string: the key must match the other hooks' cksum.
PROJECT_HASH=$(printf '%s' "$PROJECT_DIR" | cksum)
PROJECT_HASH=${PROJECT_HASH%% *}

hwip_state_present muted "$PROJECT_HASH" >/dev/null && exit 0

PROJECT=${PROJECT_DIR##*/}
[ -n "$PROJECT" ] || PROJECT=unknown
REASON=$(jq -r '.reason // empty' <<< "$INPUT" 2>/dev/null)
SESSION_ID=$(hwip_session_id "$INPUT")

# send_notify <title> <body> — a high-priority notify for this session.
send_notify() {
    local session=""
    [ -n "$SESSION_ID" ] && session="--session=$SESSION_ID"
    hwip_cli_command "$HWIP_DENIED_NOTIFY_CAP_SEC"
    # `--flag=value` for every flag: the command text is untrusted.
    # shellcheck disable=SC2086
    "${HWIP_CLI[@]}" notify --title="$1" --body="$2" --type=hook --priority=high $session >/dev/null 2>&1 || true
}

# notify_denial <what> <body> — the reason and the head of <body>.
notify_denial() {
    local text="${2:0:$HWIP_DENIED_NOTIFY_CHARS}"
    [ "${#2}" -le "$HWIP_DENIED_NOTIFY_CHARS" ] || text="$text…"
    [ -n "$REASON" ] && text="Auto mode: $REASON"$'\n\n'"$text"
    send_notify "Auto mode blocked a $1 in $PROJECT" "$text"
}

TOOL=$(jq -r '.tool_name // empty' <<< "$INPUT" 2>/dev/null)

# Before any notify: the paired Poll must find the mark.
[ "$TOOL" = REPL ] && hwip_denied_mark_put "$SESSION_ID" "$(hwip_agent_id "$INPUT")"

# OUTAGE: the classifier did not judge this call, so there is nothing to ask.
if printf '%s' "$REASON" | grep -qiE 'classifier( is)?( temporarily)? unavailable'; then
    STAMP="$HWIP_STATE_DIR/denied-outage"
    hwip_stamp_fresh "$(head -c 32 "$STAMP" 2>/dev/null)" "$HWIP_DENIED_OUTAGE_SEC" && exit 0
    mkdir -p "$HWIP_STATE_DIR" 2>/dev/null
    hwip_ask_now > "$STAMP" 2>/dev/null || exit 0
    send_notify "Auto mode classifier unavailable ($PROJECT)" \
        "Auto mode: $REASON"$'\n\n'"Every command is blocked until it recovers. Sessions retry on their own; Hwip stays quiet about it for $((HWIP_DENIED_OUTAGE_SEC / 60)) minutes."
    exit 0
fi

if [ "$TOOL" = REPL ]; then
    BODY=$(hwip_command_body "$INPUT" code)
    [ -n "$BODY" ] || exit 0
    notify_denial script "$BODY"
    exit 0
fi

BODY=$(hwip_command_body "$INPUT")
[ -n "$BODY" ] || exit 0

if hwip_user_at_terminal "$PROJECT_HASH"; then
    notify_denial command "$BODY"
    exit 0
fi

[ -n "$SESSION_ID" ] || exit 0
CMD_HASH=$(hwip_command_hash "$BODY") || exit 0
ONCE_FILE="$HWIP_STATE_DIR/approveonce-$PROJECT_HASH-$SESSION_ID"

TEXT="$BODY"
[ -n "$REASON" ] && TEXT="Auto mode: $REASON"$'\n\n'"$BODY"

hwip_cli_command "$HWIP_DENIED_CLI_CAP_SEC"
# `--flag=value` for every flag: the command text is untrusted, and as a word
# of its own one that starts with `--base-url=…` would be a flag of the CLI.
ANSWER=$("${HWIP_CLI[@]}" ask \
    --title="Auto mode blocked a command in $PROJECT. Run it?" \
    --body="$TEXT" \
    --actions="run:Run it,keep:Keep blocked" \
    --timeout="$HWIP_DENIED_DEADLINE_SEC" 2>/dev/null)

[ "$(jq -r '.actionId // empty' <<< "$ANSWER" 2>/dev/null)" = run ] || exit 0

hwip_approve_once_put "$ONCE_FILE" "$CMD_HASH" || {
    printf '[hwip-denied] could not record the approval in %s — the denial stands\n' "$HWIP_STATE_DIR" >&2
    exit 0
}

jq -n '{hookSpecificOutput: {hookEventName: "PermissionDenied", retry: true}}'