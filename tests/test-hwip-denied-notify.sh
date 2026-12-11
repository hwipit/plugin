#!/usr/bin/env bash
# A denial the user is not asked about still reaches the phone, as a high
# notify (hooks/hwip-denied.sh): every REPL script, and a Bash command while the
# user is at the terminal. The `hwip` CLI is stubbed, so no push is ever sent.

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

# Stub `hwip`: one file per subcommand, holding its argv.
cat > "$WORK/stub/hwip" <<EOF
#!/bin/bash
printf '%s\n' "\$@" > "$WORK/argv-\$1"
EOF
# Presence probe stub: idle 0 = at the terminal, no file = unknown.
cat > "$WORK/stub/ioreg" <<EOF
#!/bin/bash
[ -f "$WORK/present" ] || exit 1
printf '    | |   "HIDIdleTime" = 0\n'
EOF
chmod +x "$WORK/stub/hwip" "$WORK/stub/ioreg"

run() {
    rm -f "$WORK"/argv-*
    printf '%s' "$1" \
      | env -u TMUX -u TMUX_PANE -u SSH_CONNECTION -u HWIP_AWAY_SEC \
        HOME="$WORK/home" CLAUDE_PROJECT_DIR="$PROJECT_DIR" PATH="$WORK/stub:$PATH" \
        XDG_STATE_HOME="$WORK/state" bash "$HOOKS/hwip-denied.sh" 2>/dev/null
}
denial() {  # <tool> <field> <text>
    jq -cn --arg t "$1" --arg f "$2" --arg c "$3" \
        '{hook_event_name:"PermissionDenied", tool_name:$t, session_id:"sess-a", tool_input:{($f):$c}, reason:"[Destructive or Unwanted Actions]"}'
}
notified()  { [ -f "$WORK/argv-notify" ] && grep -qxF -- '--priority=high' "$WORK/argv-notify"; }
asked()     { [ -f "$WORK/argv-ask" ]; }
in_notify() { grep -qF -- "$1" "$WORK/argv-notify" 2>/dev/null; }
approvals() { local f=("$STATE"/approveonce-*); [ -e "${f[0]}" ]; }

CODE="await \$\`gh pr merge 811 --squash\`"

echo "[wired on Bash and REPL]"
assert "plugin.json matcher" \
    test "$(jq -r '.hooks.PermissionDenied[] | select(.hooks[].command | contains("hwip-denied.sh")) | .matcher' "$PLUGIN_JSON")" = 'Bash|REPL'

echo "[Bash at the terminal — notify, no question]"
: > "$WORK/present"
OUT=$(run "$(denial Bash command 'gh pr merge 811 --squash')")
assert "high notify"            notified
assert "carries the command"    in_notify 'gh pr merge 811 --squash'
assert "carries the reason"     in_notify 'Destructive or Unwanted Actions'
assert_not "nothing asked"      asked
assert_not "no approval record" approvals
assert "no retry"               test -z "$OUT"

echo "[REPL — notify only, at the terminal or away]"
for where in present away; do
    rm -f "$WORK/present"; [ "$where" = present ] && : > "$WORK/present"
    OUT=$(run "$(denial REPL code "$CODE")")
    assert "$where: high notify"        notified
    assert "$where: carries the code"   in_notify 'gh pr merge 811 --squash'
    assert_not "$where: nothing asked"  asked
    assert_not "$where: no approval"    approvals
    assert "$where: no retry"           test -z "$OUT"
done

echo "[a long script is cut]"
OUT=$(run "$(denial REPL code "$(printf '%0700d' 0)TAIL")")
assert "high notify"        notified
assert_not "tail not sent"  in_notify TAIL

echo "[classifier outage — one notify per machine, nothing asked]"
outage() {  # <tool> <field> <text>
    jq -cn --arg t "$1" --arg f "$2" --arg c "$3" \
        '{hook_event_name:"PermissionDenied", tool_name:$t, session_id:"sess-a", tool_input:{($f):$c}, reason:"Classifier unavailable"}'
}
rm -f "$WORK/present" "$STATE/denied-outage"; rm -rf "$STATE/denied"
OUT=$(run "$(outage Bash command 'gh pr merge 811 --squash')")
assert "away: high notify"           notified
assert "says the classifier is down" in_notify 'Classifier unavailable'
assert_not "away: nothing asked"     asked
assert_not "no approval record"      approvals
assert "no retry"                    test -z "$OUT"
OUT=$(run "$(outage REPL code "$CODE")")
assert_not "the next blocked call stays quiet" test -f "$WORK/argv-notify"
assert "a REPL denial still marks the Poll"     test -f "$STATE/denied/sess-a"
: > "$WORK/present"
OUT=$(run "$(outage Bash command 'ls')")
assert_not "at the terminal too"     test -f "$WORK/argv-notify"
echo 1000 > "$STATE/denied-outage"
OUT=$(run "$(outage Bash command 'ls')")
assert "after the window, one more notify" notified
OUT=$(run "$(denial Bash command 'gh pr merge 811 --squash')")
assert "a real denial is not held by the outage window" notified
rm -f "$STATE/denied-outage"

echo "[muted — nothing]"
: > "$STATE/muted-$HASH"
OUT=$(run "$(denial REPL code "$CODE")")
assert_not "no notify"      test -f "$WORK/argv-notify"

finish
