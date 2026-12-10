#!/usr/bin/env bash
# Fixture-based tests for scripts/context-budget.js.
#
# Guards:
#   - the real repository passes against scripts/context-budget.json
#   - growing SessionStart, UserPromptSubmit, CORE_RULES.md, or a SKILL.md
#     description fails (exit 1) and names the grown entry and byte delta
#   - adding an untracked skill fails (exit 1) and flags it as [new]
#   - shrinking context passes (exit 0) and suggests tightening the baseline
#   - --update refreshes the baseline so the subsequent check passes
#   - frontmatter description parsing handles folded, literal, quoted, and plain YAML

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUDGET_SCRIPT="$REPO_ROOT/scripts/context-budget.js"
BUDGET_JSON="$REPO_ROOT/scripts/context-budget.json"

[ -f "$BUDGET_SCRIPT" ] || { echo "script not found: $BUDGET_SCRIPT" >&2; exit 1; }
[ -f "$BUDGET_JSON" ]   || { echo "baseline not found: $BUDGET_JSON" >&2; exit 1; }
command -v node >/dev/null || { echo "node required" >&2; exit 1; }
command -v jq >/dev/null   || { echo "jq required" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0; FAIL=0; TOTAL=0
FAILED_TESTS=()

assert() {
    local desc="$1"; shift
    TOTAL=$((TOTAL + 1))
    if "$@"; then
        echo "  ✓ $desc"
        PASS=$((PASS + 1))
    else
        echo "  ✗ $desc"
        FAIL=$((FAIL + 1))
        FAILED_TESTS+=("$desc")
    fi
}

# make_fixture <name> — copy the minimal repo tree measured by context-budget.js
# into an isolated directory under $WORK so tests never mutate the real repo.
make_fixture() {
    local dest="$WORK/$1"
    rm -rf "$dest"
    mkdir -p "$dest"
    cp -R "$REPO_ROOT/hooks" "$REPO_ROOT/docs" "$REPO_ROOT/skills" "$dest/"
    cp "$REPO_ROOT/CLAUDE.md" "$dest/"
    echo "$dest"
}

run_budget() {
    OUT=$(node "$BUDGET_SCRIPT" "$@" 2>&1)
    RC=$?
}

out_has() { grep -qF -- "$1" <<<"$OUT"; }

echo "[real repo passes committed baseline]"
run_budget
assert "exits 0 on clean repo" test "$RC" -eq 0
assert "reports OK summary"    out_has "Agent context budget OK"

echo
echo "[growing SessionStart additionalContext fails]"
FIX=$(make_fixture setup-grow)
node -e '
const fs = require("fs");
const p = process.argv[1];
const src = fs.readFileSync(p, "utf8");
const next = src.replace("lifts it.", "lifts it. Extra fixture text that exceeds the budget.");
if (next === src) process.exit(2);
fs.writeFileSync(p, next, "utf8");
' "$FIX/hooks/hwip-setup.js"
run_budget --root "$FIX" --budget "$BUDGET_JSON"
assert "exits 1 when SessionStart text grows"       test "$RC" -eq 1
assert "names hook:SessionStart:muted"              out_has "hook:SessionStart:muted:"
assert "reports positive byte delta (+44 B)"        out_has "+44 B"

echo
echo "[growing UserPromptSubmit additionalContext fails]"
FIX=$(make_fixture remote-grow)
node -e '
const fs = require("fs");
const p = process.argv[1];
const src = fs.readFileSync(p, "utf8");
const next = src.replace("another message from their phone.", "another message from their phone. Extra remote context.");
if (next === src) process.exit(2);
fs.writeFileSync(p, next, "utf8");
' "$FIX/hooks/hwip-remote.sh"
run_budget --root "$FIX" --budget "$BUDGET_JSON"
assert "exits 1 when UserPromptSubmit text grows"   test "$RC" -eq 1
assert "names hook:UserPromptSubmit:keyboard-exit"  out_has "hook:UserPromptSubmit:keyboard-exit:"
assert "reports positive byte delta (+22 B)"        out_has "+22 B"

echo
echo "[growing docs/CORE_RULES.md fails across doc and hooks]"
FIX=$(make_fixture core-rules-grow)
node -e '
const fs = require("fs");
const p = process.argv[1];
const src = fs.readFileSync(p, "utf8");
const next = src.replace("### Persistence\n", "### Persistence\n\nExtra persistent rule sentence for context budget test.\n");
if (next === src) process.exit(2);
fs.writeFileSync(p, next, "utf8");
' "$FIX/docs/CORE_RULES.md"
run_budget --root "$FIX" --budget "$BUDGET_JSON"
assert "exits 1 when CORE_RULES.md grows"           test "$RC" -eq 1
assert "names doc:CORE_RULES.md"                    out_has "doc:CORE_RULES.md:"
assert "names affected SessionStart normal-quiet"   out_has "hook:SessionStart:normal-quiet:"
assert "names affected SessionStart remote"         out_has "hook:SessionStart:remote:"

echo
echo "[growing a SKILL.md description fails]"
FIX=$(make_fixture skill-grow)
node -e '
const fs = require("fs");
const p = process.argv[1];
const src = fs.readFileSync(p, "utf8");
const next = src.replace("verify with a test push.", "verify with a test push and inspect extra context.");
if (next === src) process.exit(2);
fs.writeFileSync(p, next, "utf8");
' "$FIX/skills/hwip-config/SKILL.md"
run_budget --root "$FIX" --budget "$BUDGET_JSON"
assert "exits 1 when skill description grows"       test "$RC" -eq 1
assert "names skill:hwip-config:description"        out_has "skill:hwip-config:description:"
assert "reports exact byte delta (+26 B)"           out_has "+26 B"

echo
echo "[adding an untracked skill fails as [new]]"
FIX=$(make_fixture skill-new)
mkdir -p "$FIX/skills/hwip-extra"
cat <<'EOF' > "$FIX/skills/hwip-extra/SKILL.md"
---
name: hwip-extra
description: Extra skill description not in the baseline.
---

# Extra
EOF
run_budget --root "$FIX" --budget "$BUDGET_JSON"
assert "exits 1 when a new skill is added"          test "$RC" -eq 1
assert "flags skill:hwip-extra:description [new]"   out_has "skill:hwip-extra:description [new]: 0 ->"

echo
echo "[shrinking context passes with a tighten hint]"
FIX=$(make_fixture skill-shrink)
node -e '
const fs = require("fs");
const p = process.argv[1];
const src = fs.readFileSync(p, "utf8");
const next = src.replace("install the CLI, sign in in the browser, verify with a test push.", "install CLI.");
if (next === src) process.exit(2);
fs.writeFileSync(p, next, "utf8");
' "$FIX/skills/hwip-config/SKILL.md"
run_budget --root "$FIX" --budget "$BUDGET_JSON"
assert "exits 0 when context shrinks"               test "$RC" -eq 0
assert "prints shrink note for skill"               out_has "↓ skill:hwip-config:description:"
assert "suggests --update to tighten baseline"      out_has "--update"

echo
echo "[--update refreshes a custom baseline file]"
FIX=$(make_fixture update-flow)
node -e '
const fs = require("fs");
const p = process.argv[1];
const src = fs.readFileSync(p, "utf8");
const next = src.replace("verify with a test push.", "verify with a test push plus intentional note.");
if (next === src) process.exit(2);
fs.writeFileSync(p, next, "utf8");
' "$FIX/skills/hwip-config/SKILL.md"
TMP_BUDGET="$WORK/updated-budget.json"
cp "$BUDGET_JSON" "$TMP_BUDGET"
run_budget --root "$FIX" --budget "$TMP_BUDGET" --update
assert "--update exits 0"                           test "$RC" -eq 0
run_budget --root "$FIX" --budget "$TMP_BUDGET"
assert "subsequent check against updated baseline exits 0" test "$RC" -eq 0

echo
echo "[YAML frontmatter description parser variants]"
assert "parses folded, literal, quoted, and plain descriptions" node -e '
const assert = require("assert");
const { parseSkillDescription } = require(process.argv[1]);
assert.strictEqual(
  parseSkillDescription("---\nname: a\ndescription: >\n  hello\n  world\n---\n", "a"),
  "hello world\n"
);
assert.strictEqual(
  parseSkillDescription("---\nname: b\ndescription: >-\n  hello\n  world\n---\n", "b"),
  "hello world"
);
assert.strictEqual(
  parseSkillDescription("---\nname: c\ndescription: |\n  line1\n  line2\n---\n", "c"),
  "line1\nline2\n"
);
assert.strictEqual(
  parseSkillDescription("---\nname: d\ndescription: \"quoted value\"\n---\n", "d"),
  "quoted value"
);
assert.strictEqual(
  parseSkillDescription("---\nname: e\ndescription: \x27single\x27\x27s value\x27\n---\n", "e"),
  "single\x27s value"
);
assert.strictEqual(
  parseSkillDescription("---\nname: f\ndescription: plain single line\n---\n", "f"),
  "plain single line"
);
' "$BUDGET_SCRIPT"

echo
echo "=========================================="
echo "Total: $TOTAL  |  Passed: $PASS  |  Failed: $FAIL"
echo "=========================================="
if [ "$FAIL" -gt 0 ]; then
    echo "Failed tests:"
    for t in "${FAILED_TESTS[@]}"; do echo "  - $t"; done
    exit 1
fi
