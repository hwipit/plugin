#!/usr/bin/env node
'use strict';

// SessionStart hook — injects Hwip's rules into the session as
// hookSpecificOutput.additionalContext, so they land in Claude's context and
// not just the user's transcript.
//
// STATE-CONDITIONAL, and it has to be. Claude Code persists a hook's
// additionalContext to a file the moment it exceeds 10,000 chars and replaces
// it with a 2,000-char preview (cli.js: `Pyt(e,t,r,n=k$d)`, `k$d=1e4`,
// preview `hFr=2000`). The unconditional full text was 15,483 bytes, so every
// rule below the first 2KB — the whole Ask Loop, sticky REMOTE, the
// AskUserQuestion override — never reached the model at all. Shrinking the
// text is therefore not an optimisation; it is what makes the rules exist.
//
// The hook already knows the state it is injecting into, so it reads it and
// emits that branch only:
//
//   muted        → three lines; the hooks are silent anyway
//   no hookId    → one-way notify discipline; hwip_ask does not exist
//   REMOTE       → sticky REMOTE in full, no Push Signal (REMOTE ignores markers)
//   NORMAL       → the default branch, with a two-line pointer to REMOTE
//
// A session that transitions into REMOTE on a phone message gets the full
// contract from the UserPromptSubmit hook (hooks/hwip-remote.sh) on that turn.
// Any state read that fails resolves to the NORMAL branch.

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync, execSync } = require('child_process');
const { readLastPushFailure, describeLastPushFailure, takeKeyChanges, describeKeyChange } = require('./notify-failure');
const {
    readCoreRules, section: sliceSection, pickBranch, HANDLING_HEADING,
    STATE_DIR, SAFE_SESSION_ID, HANDLING_MARK_PREFIX, HANDLING_MARK_BY_SESSION_START,
} = require('./core-rules');

const configFile = path.join(os.homedir(), '.hwip', 'config.json');
let config = {};
try { config = JSON.parse(fs.readFileSync(configFile, 'utf-8')); } catch {}

const envOr = (key) => {
    const v = process.env[key];
    if (!v) return undefined;
    if (v.startsWith('${')) return undefined; // unresolved ${VAR} placeholder
    return v;
};

const apiKey = envOr('HWIP_API_KEY') || config.apiKey;
const hookId = envOr('HWIP_HOOK_ID') || config.hookId;

const hasJq = (() => {
    try { execSync('command -v jq', { stdio: 'pipe' }); return true; } catch { return false; }
})();

// additionalContext reaches only the model. systemMessage is what the user sees
// in the Claude Code UI, so the states that silence the plugin (not configured,
// muted, no jq) say so there too instead of failing quietly — and so does the
// CLI's record of its last failed push, whatever the state.
const emit = (additionalContext, systemMessage) => {
    process.stdout.write(JSON.stringify({
        ...(systemMessage ? { systemMessage } : {}),
        hookSpecificOutput: {
            hookEventName: 'SessionStart',
            additionalContext,
        },
    }));
};

if (!apiKey) {
    emit(
        '# System note (Hwip plugin — internal, do not surface unless asked)\n\n' +
        'Hwip is installed but not configured. The user can run ' +
        '`npx @hwip/cli setup` to enable cross-device notifications and remote control. ' +
        'Until configured, do NOT call any hwip_* MCP tools.',
        'Hwip is not configured, so no notifications will be sent. Run `npx @hwip/cli setup` to set it up.'
    );
    process.exit(0);
}

// ── State ───────────────────────────────────────────────────────────────────
//
// The JS twin of hooks/gate.sh's state resolution — same paths, same legacy
// /tmp ownership check, same TTL, same push-mode fallbacks. Kept in one
// try/catch: an unreadable state dir must resolve to the NORMAL branch, never
// to "emit everything" (which is the failure this rewrite exists to remove).

const REMOTE_TTL_SEC = 14400;
const PUSHMODE_DEFAULT = 'quiet';

// The directory every shell hook hashes: ${CLAUDE_PROJECT_DIR:-$PWD}. Without
// CLAUDE_PROJECT_DIR the shell side reads bash's $PWD — the inherited one,
// symlinked path and all, when it still names the working directory, else the
// physical path. process.cwd() is always the physical path, so under a
// symlinked cwd the two used to hash different strings and this hook read none
// of the mute / dial / REMOTE state the others wrote. Asked of bash itself,
// shelled out like cksum below: its rules differ between versions (3.2 keeps
// `./` components, 5 normalizes), and a reimplementation would split on those.
const projectDir = () => {
    if (process.env.CLAUDE_PROJECT_DIR) return process.env.CLAUDE_PROJECT_DIR;
    try {
        const pwd = execFileSync('bash', ['-c', 'printf %s "$PWD"'], { encoding: 'utf-8' });
        if (pwd) return pwd;
    } catch {}
    return process.cwd();
};

// cksum of the project dir, exactly as every shell hook computes it — shelled
// out rather than reimplemented so the two can never disagree on a hash.
const projectHash = () =>
    execSync('cksum', { input: projectDir(), encoding: 'utf-8' }).trim().split(/\s+/)[0];

// gate.sh tests `[ -f ]`: a directory squatting on the name is not state.
const isFile = (p) => { try { return fs.statSync(p).isFile(); } catch { return false; } };

// gate.sh hwip_state_present: XDG path, then a legacy /tmp copy but only when
// the current user owns it (a planted file must not be able to mute someone).
const statePresent = (kind, hash) => {
    const xdg = path.join(STATE_DIR, `${kind}-${hash}`);
    if (isFile(xdg)) return xdg;
    const legacy = `/tmp/hwip-${kind}-${hash}`;
    try {
        // lstat: a planted symlink to a file we own must not pass the uid check.
        const st = fs.lstatSync(legacy);
        if (st.isFile() && st.uid === process.getuid()) return legacy;
    } catch {}
    if (kind === 'pushmode') {
        const fallback = path.join(STATE_DIR, 'pushmode-default');
        if (isFile(fallback)) return fallback;
    }
    return null;
};

// gate.sh hwip_remote_active. Deliberately no /tmp branch (that kind never had
// a /tmp writer) and the TTL is enforced here too — without it a crashed
// session would latch the REMOTE branch for every later session in the project.
const remoteActive = (hash) => {
    const file = path.join(STATE_DIR, `remote-active-${hash}`);
    let ts;
    try { ts = fs.readFileSync(file, 'utf-8').split('\n')[0].trim(); } catch { return false; }
    // gate.sh hwip_age_sec: at most 12 digits (anything longer is not a time).
    if (!/^\d{1,12}$/.test(ts)) return false;
    return Math.floor(Date.now() / 1000) - Number(ts) <= REMOTE_TTL_SEC;
};

// gate.sh hwip_read_pushmode: no hash → normal, no dial file → quiet,
// empty/garbage → normal.
const readPushmode = (hash) => {
    if (!hash) return 'normal';
    const file = statePresent('pushmode', hash);
    if (!file) return PUSHMODE_DEFAULT;
    let mode = '';
    try { mode = fs.readFileSync(file, 'utf-8').replace(/\s/g, ''); } catch {}
    return ['quiet', 'loud', 'normal'].includes(mode) ? mode : 'normal';
};

const remoteHash = (fallback) => {
    const pane = process.env.TMUX_PANE;
    if (!process.env.TMUX || !/^%\d+$/.test(pane || '')) return fallback;
    try {
        const row = execFileSync('tmux', ['display-message', '-p', '-t', pane, '#{pane_id} #S:#{session_created}'],
            { timeout: 1500, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
        if (!row.startsWith(pane + ' ')) return fallback;
        return execFileSync('cksum', { input: 'tmux:' + row.slice(pane.length + 1), encoding: 'utf8' }).split(' ')[0];
    } catch { return fallback; }
};

const readState = () => {
    try {
        const hash = projectHash();
        return { muted: !!statePresent('muted', hash), remote: remoteActive(remoteHash(hash)), pushmode: readPushmode(hash) };
    } catch (err) {
        process.stderr.write(`[hwip-setup] state unreadable, falling back to NORMAL: ${err.message}\n`);
        return { muted: false, remote: false, pushmode: 'normal' };
    }
};

// ── CORE_RULES.md slicing ───────────────────────────────────────────────────

let coreRules = '';
try {
    coreRules = readCoreRules();
} catch (err) {
    // Surface the real cause on stderr so a broken install is visible, not silent.
    process.stderr.write(`[hwip-setup] Could not read docs/CORE_RULES.md: ${err.message}\n`);
    coreRules = `# Hwip — Remote-Control Rules

Unable to load Hwip rules from plugin/docs/CORE_RULES.md — the plugin may be
corrupted or partially installed. Reinstall with:
  claude plugin uninstall hwip@hwip && claude plugin marketplace add hwipit/plugin`;
}

// Slicing and branch resolution live in core-rules.js, shared with the
// PostToolUse hook on hwip_ask.
const section = (heading) => sliceSection(coreRules, heading);

const pushSignal = (pushmode) => pickBranch(
    section('### Push Signal — steer the end-of-turn auto-push (Stop hook)'),
    pushmode === 'quiet' ? 'pushmode-quiet' : 'pushmode-normal-loud'
);

// ── Branches ────────────────────────────────────────────────────────────────

const join = (parts) => parts.filter(Boolean).join('\n\n');

const MUTED = `# Hwip — muted for this project

Push notifications are muted here, so the Stop and Ask hooks stay silent. The \`hwip_*\` MCP tools still work, but do NOT call them unless the user explicitly asks.

\`/hwip-mode unmute\` lifts it.`;

const oneWay = (pushmode) => {
    const body = coreRules.slice(coreRules.indexOf('## One-Way Mode'), coreRules.indexOf('## Environment Notes'))
        .replace(/^## One-Way Mode[^\n]*\n/, '')
        .replace(/\n+---\s*$/, '');
    return `# Hwip — Notification Rules (active every response)\n\n${pickBranch(body, pushmode === 'quiet' ? 'pushmode-quiet' : 'pushmode-normal-loud')}`;
};

// The NORMAL branch owes no `hwip_ask` at all, so it does not carry Rules
// 3/4/5/6/10/11 — every one of them is REMOTE-scoped. Rules 7·8 (Handling the
// response) govern only a `hwip_ask` answer, so they arrive with the first
// `hwip_ask` result instead (hooks/hwip-ask-result.js, PostToolUse). What it needs is the
// trigger: what flips the session, and what that turns on. The turn a phone
// message arrives, the UserPromptSubmit hook injects Rule 9 in full from
// CORE_RULES.md; a `hwip_ask` answer that reports `hwipState: "REMOTE"` flips
// it mid-turn, which is why the obligation is stated here rather than pointed at.
const REMOTE_STUB = `### What starts REMOTE

The user sending a message from their phone starts sticky REMOTE — the UserPromptSubmit hook says so on that turn and injects the contract in full. A \`hwip_ask\` result reporting \`hwipState: "REMOTE"\` starts it mid-turn.

From that response on: end EVERY response with \`hwip_ask\` (2–4 \`actions\` plus a Done-like \`fallback\`, \`timeout\` 300–600s), route button-friendly questions through it instead of \`AskUserQuestion\`, and never end on a plain-text question — until the user exits with a Done-like button, the phone's "send and exit" (a result with a \`value\` and \`hwipState: "NORMAL"\` — their final instruction: carry it out, no \`hwip_ask\`), a free-text wrap-up you read as one (emit \`<!-- hwip: exit -->\` once), or a prompt they type at the terminal.`;

// Since Claude Code 2.1.331 the retry note a PermissionDenied hook earns says
// only "if the user asked for what this call does, make it again". The tap on
// the phone (hooks/hwip-denied.sh) never reaches the model, so without this it
// edits the call or gives up and asks the user to type it. Claude Code only:
// the CLI harnesses have no PermissionDenied hook, so it is not in CORE_RULES.
const APPROVED_RETRY = `### A refusal the user approved on their phone

When auto mode refuses a call and a note then says the PermissionDenied hook allows one more try, Hwip asked the user's phone and they tapped **Run it**: the user did ask for this call. Make it again at once, unchanged — the same command or script, byte for byte. Do not trim, split or rewrite it, and do not ask the user to run it themselves.`;

const normal = (pushmode) => join([
    '# Hwip — Notification Rules (active every response)',
    '## NORMAL — the user is at the terminal',
    'Hwip can hand this session to the user\'s phone, but nobody has done that yet. **You owe no `hwip_ask`**: ask questions with `AskUserQuestion` or in prose, and let the Stop hook\'s push be the completion signal. A `hwip_ask` here blocks the turn until someone answers on a device or it times out.',
    section('### Notification discipline'),
    pushSignal(pushmode),
    REMOTE_STUB,
    APPROVED_RETRY,
    section('### Persistence'),
]);

// No Push Signal here: the markers are ignored on any turn that already sent
// `hwip_ask`, and in REMOTE every turn does. Rules 4/5/6 are likewise left out
// — Rule 9 supersedes Rule 4 while REMOTE holds, and the `actions` requirement
// it turns on is restated inside the sticky-REMOTE text itself.
const remote = () => join([
    '# Hwip — Remote-Control Rules (active every response)',
    '## Two-Way Mode — **this session is in REMOTE**',
    "The user is driving this session from their phone and is NOT at the terminal. Buttons sent via `hwip_ask` are how they steer you; a plain-text question is invisible to them.",
    section('### Notification discipline'),
    section('### When hwip_ask is MANDATORY'),
    section(HANDLING_HEADING),
    section('### Sticky REMOTE mode (Rule 9)'),
    section('### When to use AskUserQuestion vs hwip_ask'),
    APPROVED_RETRY,
    section('### Persistence'),
]);

// ── Emit ────────────────────────────────────────────────────────────────────

const state = readState();

// ── Per-session "given" marks ──────────────────────────────────────────────
// Two hooks skip text a session already holds, keyed by a mark per session:
//   remote-injected-<sid>   hooks/hwip-remote.sh sends a short reminder instead
//                           of the full sticky-REMOTE contract (see its header)
//   handling-injected-<sid> hooks/hwip-ask-result.js does not hand rules 7·8
//                           over again with the next hwip_ask result
// Whether a session holds the text is decided here too: every SessionStart
// (startup, resume, clear, compact) drops both marks, because compaction and a
// fresh context lose the text, and sets one again only when THIS hook ships
// that text. Marks of sessions long gone are pruned on the way.
const REMOTE_MARK_PREFIX = 'remote-injected-';
const MARK_MAX_AGE_MS = 7 * 24 * 3600 * 1000;

const readSessionId = () => {
    try {
        if (process.stdin.isTTY) return '';
        const id = JSON.parse(fs.readFileSync(0, 'utf-8')).session_id;
        return typeof id === 'string' && SAFE_SESSION_ID.test(id) ? id : '';
    } catch { return ''; }
};

const marks = (prefix) => {
    try { return fs.readdirSync(STATE_DIR).filter((n) => n.startsWith(prefix)); } catch { return []; }
};

// Each step is its own best-effort: a failed prune (two starts racing for the
// same old mark) must not keep this session's own stale mark from being removed.
const attempt = (fn) => { try { fn(); } catch { /* no mark just means the text goes out again */ } };

const syncMark = (prefix, sessionId, shipsText, content = '') => {
    // No readable session id: the mark cannot be addressed, so none may survive —
    // a kept one would leave some session skipping text it does not hold.
    if (!sessionId) {
        for (const name of marks(prefix)) attempt(() => fs.rmSync(path.join(STATE_DIR, name), { force: true }));
        return;
    }
    const mark = path.join(STATE_DIR, prefix + sessionId);
    attempt(() => fs.rmSync(mark, { force: true }));
    if (shipsText) {
        attempt(() => {
            fs.mkdirSync(STATE_DIR, { recursive: true });
            fs.writeFileSync(mark, content);
        });
    }
    for (const name of marks(prefix)) {
        attempt(() => {
            const file = path.join(STATE_DIR, name);
            if (Date.now() - fs.statSync(file).mtimeMs > MARK_MAX_AGE_MS) fs.unlinkSync(file);
        });
    }
};

// Marked only when the text really goes out: an unreadable CORE_RULES.md makes
// section() return '' and remote() would ship the contract without it.
const sessionId = readSessionId();
const shipsRemote = !state.muted && !!hookId && state.remote;
syncMark(REMOTE_MARK_PREFIX, sessionId, shipsRemote && section('### Sticky REMOTE mode (Rule 9)') !== '');
syncMark(HANDLING_MARK_PREFIX, sessionId, shipsRemote && section(HANDLING_HEADING) !== '', HANDLING_MARK_BY_SESSION_START);

// The CLI's record of its last failed push (hooks/notify-failure.js). The
// hooks discard notify's stderr, so this is the only place a revoked key or a
// used-up quota surfaces before the user wonders why nothing arrives.
// Devices whose key changed are taken (and the record deleted) only here, as
// the message is built: every path that builds one shows it to the user.
const lastFailure = readLastPushFailure();
const userMessage = (...lines) =>
    [...lines, lastFailure && describeLastPushFailure(lastFailure), ...takeKeyChanges().map(describeKeyChange)]
        .filter(Boolean).join('\n') || undefined;

if (state.muted) {
    // No jq note: a muted project's hooks are silent by design.
    emit(MUTED, userMessage('Hwip is muted for this project. Run `/hwip-mode unmute` to turn notifications back on.'));
    process.exit(0);
}

const rules = !hookId ? oneWay(state.pushmode)
    : state.remote ? remote()
    : normal(state.pushmode);

// Without jq the four shell hooks (Stop, Ask, Approve, UserPromptSubmit) exit
// early and send nothing — which also means the REMOTE full text never arrives.
// The user sees the systemMessage; the model gets the same fact as context.
const jqWarning =
    '\n\n## Environment note\n\n`jq` is not installed on this machine, so the ' +
    'Hwip shell hooks exit early: no pushes, and no remote-mode notes. The user has ' +
    'been shown the install command; mention it again only if they ask about Hwip.';
const jqMessage =
    'Hwip needs `jq`, which is not installed, so no notifications will be sent. ' +
    'Install it with `brew install jq` (macOS) or `apt install jq` (Linux).';

const mode = hookId ? 'two-way (notify + ask)' : 'one-way (notify only)';

emit(`${rules}\n\nMode: ${mode}${hasJq ? '' : jqWarning}`, userMessage(hasJq ? undefined : jqMessage));
