#!/usr/bin/env bash
# Fixture-based tests for hooks/hwip-watch-pr.sh (PostToolUse): a `gh pr create`
# that printed a pull request URL starts a detached `hwip watch-pr`.
#
# The `hwip` and `npx` CLIs are stubbed, so nothing is watched and no push is sent.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/../hooks/hwip-watch-pr.sh"
GATE="$SCRIPT_DIR/../hooks/gate.sh"
PLUGIN_JSON="$SCRIPT_DIR/../.claude-plugin/plugin.json"

[ -f "$HOOK" ] || { echo "hook script not found: $HOOK" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq required" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STUB="$WORK/stub"
NPX_ONLY="$WORK/npx-only"
STATE="$WORK/state/hwip"
PROJECT_DIR="$WORK/project"
mkdir -p "$STUB" "$NPX_ONLY" "$STATE" "$PROJECT_DIR" "$WORK/home"
HASH=$(printf '%s' "$PROJECT_DIR" | cksum | cut -d' ' -f1)

# The watcher stub records its argv and stays alive, as the real one does: a hook
# that waited for it, or handed it the hook's stdout, would hang the call below.
cat > "$STUB/hwip" <<EOF
#!/bin/bash
# The support probe; STUB_OLD is a CLI from before \`watch-pr\`, which prints every
# command's usage and exits 0.
if [ "\$2" = --help ]; then
    [ -n "\${STUB_MUTE:-}" ] && exit 124
    [ -n "\${STUB_OLD:-}" ] && echo "Usage: hwip <command>" || echo "Usage: hwip watch-pr [<number|url|branch>]"
    exit 0
fi
echo "\$\$" > "$WORK/pid"
echo watching
printf '%s\n' "\$@" > "$WORK/argv.tmp" && mv "$WORK/argv.tmp" "$WORK/argv"
exec sleep 30
EOF
sed 's/argv/npx-argv/g' "$STUB/hwip" > "$NPX_ONLY/npx"
# `gh` as the verifier calls it: who is signed in, and who opened the pull
# request how long ago (STUB_AUTHOR, STUB_AGE seconds).
cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "api user") echo me ;;
    "pr view") [ -z "${STUB_VIEW_FAIL:-}" ] || exit 1; jq -n --arg a "${STUB_AUTHOR:-me}" --argjson age "${STUB_AGE:-5}" \
        '{author: {login: $a}, createdAt: (now - $age | floor | todateiso8601)}' ;;
    *) exit 1 ;;
esac
EOF
cp "$STUB/gh" "$NPX_ONLY/gh"
chmod +x "$STUB/hwip" "$NPX_ONLY/npx" "$STUB/gh" "$NPX_ONLY/gh"
for tool in bash env cat jq grep sort head cksum mkdir find id sleep mv dirname nohup; do
    ln -s "$(command -v "$tool")" "$NPX_ONLY/$tool"
done

PASS=0; FAIL=0; TOTAL=0
FAILED_TESTS=()
assert() {
    local desc="$1"; shift
    TOTAL=$((TOTAL + 1))
    if "$@"; then echo "  ✓ $desc"; PASS=$((PASS + 1));
    else echo "  ✗ $desc"; FAIL=$((FAIL + 1)); FAILED_TESTS+=("$desc"); fi
}

URL="https://github.com/owner/repo/pull/12"

input() { # <command> <stdout>
    jq -n --arg c "$1" --arg o "$2" \
        '{session_id:"s1",tool_name:"Bash",tool_input:{command:$c},tool_response:{stdout:$o,stderr:""}}'
}

# run <command> <stdout> [VAR=value…] — sets OUT, RC, SECONDS_TAKEN
run() {
    local command="$1" stdout="$2"; shift 2
    stop_watcher
    rm -f "$WORK/argv" "$WORK/npx-argv" "$STATE"/watch-pr-*.log
    local start=$SECONDS
    OUT=$(input "$command" "$stdout" | env -u TMUX -u HWIP_WATCH_PR -u GH_HOST -u GH_CONFIG_DIR -u XDG_CONFIG_HOME \
        HOME="$WORK/home" XDG_STATE_HOME="$WORK/state" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
        HWIP_HOOK_ID=hook-1 CLAUDE_CODE_ENTRYPOINT=cli PATH="$STUB:$PATH" "$@" bash "$HOOK" 2>&1)
    RC=$?
    SECONDS_TAKEN=$((SECONDS - start))
}
stop_watcher() {
    [ -f "$WORK/pid" ] || return 0
    kill "$(cat "$WORK/pid")" 2>/dev/null
    rm -f "$WORK/pid"
}
wait_for() { local i=0; while [ ! -f "$1" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done; [ -f "$1" ]; }
argv_is() { [ "$(cat "$WORK/argv" 2>/dev/null)" = "$(printf '%s\n' "$@")" ]; }
silent() { [ "$RC" -eq 0 ] && [ -z "$OUT" ] && sleep 0.3 && [ ! -f "$WORK/argv" ]; }
started() { [ "$RC" -eq 0 ] && wait_for "$WORK/argv" && argv_is watch-pr "${1:-$URL}"; }
# The verifier ran, said why, and started no watcher.
refused() {
    local i=0
    while ! grep -qs "not watching" "$STATE"/watch-pr-*.log && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    [ "$RC" -eq 0 ] && grep -qs "not watching" "$STATE"/watch-pr-*.log && [ ! -f "$WORK/argv" ]
}
message_has() { printf '%s' "$OUT" | jq -e --arg s "$1" '.systemMessage | contains($s)' >/dev/null; }

echo "starts a detached watcher"
run "gh pr create --draft --fill" "$URL"
assert "gh pr create → hwip watch-pr <url>" started
assert "returns while the watcher still runs" test "$SECONDS_TAKEN" -lt 10
assert "the watcher is alive after the hook" kill -0 "$(cat "$WORK/pid")"
assert "systemMessage names the pull request" message_has "owner/repo#12"
assert "systemMessage names the off switch" message_has "HWIP_WATCH_PR=0"
LOG="$STATE/watch-pr-$(printf '%s' "$URL" | cksum | cut -d' ' -f1).log"
assert "the watcher writes to its log" grep -q watching "$LOG"

for command in "git push -u origin x && gh pr create --fill" 'GH_TOKEN=$(gh auth token -u me) gh pr create' \
    "gh -R owner/repo pr create" "rtk proxy gh pr create" "if gh pr create --fill; then :; fi" \
    "timeout 120 gh pr create" "! gh pr create" $'cd /x\ngh pr create' $'gh \\\n  pr create' $'gh pr \\\ncreate' \
    'gh pr create --title "add --dry-run to deploy"'; do
    run "$command" "$URL"
    assert "starts for: ${command//$'\n'/ ; }" started
done
run "gh pr create" "Creating pull request for x into main"$'\n\n'"$URL"
assert "takes the URL out of surrounding output" started
run "gh pr create" "$URL"$'\r'
assert "a CRLF line end" started
run "gh pr create" "$URL"$'\n'"$URL;--to=other \$(touch $WORK/pwned)"
assert "only the URL is passed on" started

echo "only a pull request the signed-in account just opened"
run "gh pr create" "$URL" STUB_AUTHOR=someone-else
assert "someone else's pull request" refused
run "grep 'gh pr create' CONTRIBUTING.md; cat notes.txt" "$URL" STUB_AGE=86400
assert "an old pull request" refused
run "gh pr create" "$URL" STUB_AGE=500
assert "opened minutes ago" started
GHE="https://ghe.corp.example/owner/repo/pull/12"
run "gh pr create" "$GHE"
assert "a host gh knows nothing of" silent
run "gh pr create" "$GHE" GH_HOST=ghe.corp.example
assert "the GH_HOST host" started "$GHE"
mkdir -p "$WORK/home/.config/gh"
printf 'github.com:\n    user: me\nghe.corp.example:\n    user: me\n' > "$WORK/home/.config/gh/hosts.yml"
run "gh pr create" "$GHE"
assert "a host in gh's hosts.yml" started "$GHE"
rm -f "$WORK/home/.config/gh/hosts.yml"
run "gh pr create" "$URL" STUB_VIEW_FAIL=1
assert "gh cannot say who opened it" refused
# Refused by the verifier, so the three that are tried leave no watcher behind.
newest_three() {
    message_has "repo#14" && message_has "repo#13" && message_has "repo#12" && ! message_has "repo#11"
}
run "gh pr create" "${URL%12}14"$'\n'"${URL%12}11"$'\n'"$URL"$'\n'"${URL%12}13" STUB_AUTHOR=someone-else
assert "four URLs → the three highest numbers" newest_three

echo "starts nothing"
for off in 0 off false no; do
    run "gh pr create" "$URL" HWIP_WATCH_PR="$off"
    assert "HWIP_WATCH_PR=$off" silent
done
touch "$STATE/muted-$HASH"
run "gh pr create" "$URL"
assert "muted project" silent
rm -f "$STATE/muted-$HASH"
run "gh pr create" "$URL" HWIP_HOOK_ID=
assert "no hook id" silent
run "gh pr create" "$URL" CLAUDE_CODE_ENTRYPOINT=sdk-cli
assert "headless session" silent
for command in "gh pr view 12 --json url" "gh pr list" "cat create-pr-notes.md" "gh pr created-by-me"; do
    run "$command" "$URL"
    assert "not a create: $command" silent
done
run "gh pr comment 9 --body 'then gh pr create '" "$URL#issuecomment-1"
assert "a comment URL is not a new pull request" silent
run "gh pr create --web" "Opening github.com/owner/repo in your browser."
assert "no URL in the output" silent
run "gh pr create" "https://github.com/owner/repo/issues/12"
assert "an issue URL is not a pull request" silent

echo "CLI resolution"
no_watch_pr() {
    message_has "npm i -g @hwip/cli" && sleep 0.3 && [ ! -f "$WORK/argv" ] && ! ls "$STATE"/watch-pr-*.log >/dev/null 2>&1
}
run "gh pr create" "$URL" STUB_OLD=1
assert "an installed hwip without watch-pr → says to update, starts nothing" no_watch_pr
run "gh pr create" "$URL" STUB_MUTE=1
assert "a look that times out with no answer still watches" started
run "gh pr create" "$URL" PATH="$NPX_ONLY"
PIN=$(sed -n 's/^HWIP_CLI_PIN=//p' "$GATE")
npx_argv() { wait_for "$WORK/npx-argv" && [ "$(cat "$WORK/npx-argv")" = "$(printf '%s\n' -y "@hwip/cli@$PIN" watch-pr "$URL")" ]; }
assert "no hwip on PATH → pinned npx" npx_argv
stop_watcher
# The other hooks' command line keeps its time bound around the same resolution.
bounded() {
    PATH="$STUB:$PATH" bash -c '. "$1"; hwip_cli_command 5
        case "${HWIP_CLI[0]##*/}" in timeout | gtimeout | perl) ;; *) exit 1 ;; esac
        [[ " ${HWIP_CLI[*]} " == *" 5 $2 " ]]' _ "$GATE" "$STUB/hwip"
}
assert "hwip_cli_command still bounds the CLI" bounded

echo "wiring"
mkdir -p "$WORK/nojq" && ln -s "$(command -v cat)" "$WORK/nojq/cat"
drains_without_jq() {
    head -c 1048576 /dev/zero | env PATH="$WORK/nojq" "$(command -v bash)" "$HOOK" >/dev/null 2>&1
    [ "${PIPESTATUS[0]}${PIPESTATUS[1]}" = 00 ]
}
assert "stdin is drained with no jq" drains_without_jq
registered() {
    jq -e '[.hooks.PostToolUse[] | select(.matcher == "Bash") | .hooks[].command] | any(contains("hwip-watch-pr.sh"))' \
        "$PLUGIN_JSON" >/dev/null
}
assert "plugin.json runs it on PostToolUse(Bash)" registered

echo "=========================================="
echo "Total: $TOTAL  |  Passed: $PASS  |  Failed: $FAIL"
echo "=========================================="
if [ "$FAIL" -gt 0 ]; then
    echo "Failed tests:"
    for t in "${FAILED_TESTS[@]}"; do echo "  - $t"; done
    exit 1
fi
