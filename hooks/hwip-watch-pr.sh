#!/usr/bin/env bash
# PostToolUse(Bash) hook — when the agent has just opened a pull request, watch
# it: `hwip watch-pr <url>`, detached, so failed checks, a conflict and reviews
# reach the phone without anyone starting the watch by hand.
#
# Whether a command really created a pull request is not read off the command
# string: `rtk`, `timeout`, `if`, line continuations and quoted mentions make that
# a guess. The command only has to mention `gh … pr create`; what decides is
# GitHub — the detached half (`--watch <url>`) watches the pull request only when
# the signed-in `gh` account opened it within the last 10 minutes.
#
# The watcher outlives this hook and the session. It exits when the pull request
# is merged or closed, and the CLI's per-pull-request lock keeps a second one
# from starting, so nothing here tracks or dedupes them. No `--to`: without it
# the CLI types a "fix" answer into the tmux agent session it runs in, which is
# this one (it inherits TMUX).
#
# Off: `HWIP_WATCH_PR=0` (or off/false/no), or a muted project.

# ── Detached half: verify, then become the watcher. Output is the log. ───────
if [ "${1:-}" = --watch ]; then
    URL=$2
    HOST=${URL#https://}
    . "$(dirname "${BASH_SOURCE[0]}")/gate.sh"
    ME=$(gh api user --hostname "${HOST%%/*}" --jq .login)
    PR=$(gh pr view "$URL" --json author,createdAt)
    # `-n` first: a failed `gh` leaves nothing, and jq's exit code on no input is not the same in every version.
    if [ -z "$PR" ] || ! jq -e --arg me "$ME" \
        '$me != "" and .author.login == $me and now - (.createdAt | fromdateiso8601) < 600' \
        <<< "$PR" >/dev/null; then
        echo "hwip-watch-pr: not watching $URL — not opened by '$ME' in the last 10 minutes, or gh could not say"
        exit 0
    fi
    hwip_cli_argv
    exec "${HWIP_CLI[@]}" watch-pr "$URL"
fi

# Drain stdin before any exit: returning while Claude Code is still writing the
# hook input leaves the writer to take a SIGPIPE.
INPUT=$(cat)

# This runs after every Bash call: leave before forking anything else when it
# can't be a `pr create`.
case "$INPUT" in *gh*pr*create*) ;; *) exit 0 ;; esac

case "${HWIP_WATCH_PR:-}" in 0 | off | false | no) exit 0 ;; esac
# Not for `claude -p` or the Agent SDK: a scripted run is nobody's session to
# type an answer into.
case "${CLAUDE_CODE_ENTRYPOINT:-cli}" in sdk-*) exit 0 ;; esac
command -v jq >/dev/null 2>&1 || exit 0

COMMAND=$(jq -r '.tool_input.command // empty' <<< "$INPUT" 2>/dev/null)
PR_CREATE='gh[[:space:]].*pr[[:space:]\\]+create([^[:alnum:]_-]|$)'
[[ "$COMMAND" =~ $PR_CREATE ]] || exit 0

. "$(dirname "${BASH_SOURCE[0]}")/gate.sh"

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
# `printf '%s'`, NOT a here-string: the key must match the other hooks' cksum.
PROJECT_HASH=$(printf '%s' "$PROJECT_DIR" | cksum)
PROJECT_HASH=${PROJECT_HASH%% *}
hwip_state_present muted "$PROJECT_HASH" >/dev/null && exit 0
# A question needs the two-way hook; without one the watcher only fails.
[ -n "$(hwip_hook_id)" ] || exit 0

# `gh` prints the new pull request's URL on a line of its own. What was printed is
# untrusted — nothing but such a URL leaves it, as one argument.
PR_URL='https://[A-Za-z0-9.-]+/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+'
URLS=$(jq -r '.tool_response.stdout // empty' <<< "$INPUT" 2>/dev/null |
    grep -E "^${PR_URL}[[:space:]]*$" | grep -oE "$PR_URL" | sort -u | sort -t/ -k7,7 -rn | head -n 3)
[ -n "$URLS" ] || exit 0

# Only hosts `gh` is already set up for: it sends a token to the URL's host.
GH_HOSTS="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}/hosts.yml"
known_host() {
    [ "$1" = github.com ] || [ "$1" = "${GH_HOST:-}" ] ||
        grep -qsxF "$1:" "$GH_HOSTS"
}

# An installed `hwip` from before 0.1.33 has no `watch-pr` and would fail only in
# the log. Its exit code does not say so; its usage text does. The pinned `npx`
# fallback needs no look.
if command -v hwip >/dev/null 2>&1; then
    hwip_cli_command 2
    case "$("${HWIP_CLI[@]}" watch-pr --help 2>&1)" in
        # No answer (a timeout) is not a "no": watch, and let the log tell.
        '' | *"Usage: hwip watch-pr"*) ;;
        *)
            jq -n '{systemMessage: "hwip: not watching the pull request — the installed hwip has no watch-pr. Update: npm i -g @hwip/cli"}'
            exit 0
            ;;
    esac
fi

mkdir -p "$HWIP_STATE_DIR" 2>/dev/null || exit 0
MESSAGE=
while IFS= read -r URL; do
    HOST=${URL#https://}
    known_host "${HOST%%/*}" || continue
    LOG_KEY=$(printf '%s' "$URL" | cksum)
    LOG="$HWIP_STATE_DIR/watch-pr-${LOG_KEY%% *}.log"
    # All three streams are redirected, so Claude Code does not wait on it.
    # `;`, not `&&`: `a && b &` backgrounds a subshell that keeps this hook's stdout.
    (
        umask 077
        nohup "$BASH" "${BASH_SOURCE[0]}" --watch "$URL" </dev/null >>"$LOG" 2>&1 &
    )
    REF=${URL#https://*/}
    MESSAGE="${MESSAGE}${MESSAGE:+; }hwip: watching ${REF%/pull/*}#${URL##*/} if you just opened it (off: HWIP_WATCH_PR=0, log: $LOG)"
done <<< "$URLS"
[ -n "$MESSAGE" ] || exit 0

jq -n --arg message "$MESSAGE" '{systemMessage: $message}'
