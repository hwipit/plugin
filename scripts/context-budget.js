#!/usr/bin/env node
'use strict';

/**
 * Measure the session-resident agent context emitted by this plugin and
 * compare it against the committed baseline in scripts/context-budget.json.
 *
 * What is measured (UTF-8 bytes + approx tokens at ~4 bytes/token):
 *   - SessionStart (hooks/hwip-setup.js) additionalContext for every branch
 *   - UserPromptSubmit (hooks/hwip-remote.sh) additionalContext for every branch
 *   - PostToolUse (hooks/hwip-ask-result.js) additionalContext
 *   - Frontmatter descriptions of every skills/<name>/SKILL.md
 *   - Authoritative context docs (docs/CORE_RULES.md, CLAUDE.md)
 *
 * Exits 1 when any tracked entry grows above the baseline or a new untracked
 * entry appears. When growth is intentional, refresh the baseline with
 * `node scripts/context-budget.js --update` and commit it in the same PR so
 * reviewers can inspect the delta.
 *
 * Usage:
 *   node scripts/context-budget.js [--update] [--json] [--root <dir>] [--budget <file>]
 */

const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const DEFAULT_ROOT = path.resolve(__dirname, '..');
const DEFAULT_BUDGET = path.join(__dirname, 'context-budget.json');
const TOKEN_DIVISOR = 4;

const utf8Bytes = (text) => Buffer.byteLength(text, 'utf8');
const approxTokens = (bytes) => Math.ceil(bytes / TOKEN_DIVISOR);

/** Ensure a required binary is reachable on PATH before running hooks. */
const requireBinary = (name) => {
    try {
        execFileSync(name, ['--version'], { stdio: 'pipe' });
    } catch {
        throw new Error(`Required binary "${name}" was not found on PATH.`);
    }
};

/** Compute the cksum hash of a project directory, matching hooks/gate.sh. */
const cksumOf = (str) =>
    execFileSync('cksum', [], { input: str, encoding: 'utf8' }).trim().split(/\s+/)[0];

const sha256Of = (str) =>
    crypto.createHash('sha256').update(str, 'utf8').digest('hex');

/**
 * Extract the YAML frontmatter `description` field from a SKILL.md file.
 * Supports folded (>), literal (|), quoted ("..." / '...'), and plain scalars.
 */
const parseSkillDescription = (markdown, fileLabel) => {
    const normalized = markdown.replace(/\r\n/g, '\n');
    const fmMatch = normalized.match(/^---\n([\s\S]*?)\n---(?:\n|$)/);
    if (!fmMatch) {
        throw new Error(`Missing YAML frontmatter in ${fileLabel}`);
    }
    const lines = fmMatch[1].split('\n');
    const descIndex = lines.findIndex((line) => /^description\s*:/.test(line));
    if (descIndex === -1) {
        throw new Error(`Missing "description" in frontmatter of ${fileLabel}`);
    }

    const rawValue = lines[descIndex].replace(/^description\s*:\s*/, '').trim();

    // Block scalar (> / >- / >+ / | / |- / |+)
    const blockMatch = rawValue.match(/^([>|])([+-])?(\d+)?(?:\s+#.*)?$/);
    if (blockMatch) {
        const style = blockMatch[1];
        const chomp = blockMatch[2] || '';
        const explicitIndent = blockMatch[3] ? Number(blockMatch[3]) : null;

        const blockLines = [];
        for (let i = descIndex + 1; i < lines.length; i++) {
            const line = lines[i];
            if (line.trim() === '') {
                blockLines.push('');
                continue;
            }
            if (!/^[ \t]/.test(line)) break;
            blockLines.push(line);
        }

        // Determine indentation from explicit indicator or first non-empty line.
        let indent = explicitIndent;
        if (indent === null) {
            const firstNonEmpty = blockLines.find((l) => l.trim() !== '');
            indent = firstNonEmpty ? firstNonEmpty.match(/^ */)[0].length : 0;
        }
        const stripped = blockLines.map((l) => (l === '' ? '' : l.slice(Math.min(indent, l.match(/^ */)[0].length))));

        let trailingBlanks = 0;
        while (stripped.length > 0 && stripped[stripped.length - 1] === '') {
            stripped.pop();
            trailingBlanks++;
        }

        let body;
        if (style === '|') {
            body = stripped.join('\n');
        } else {
            // YAML folded scalar: join single line breaks between plain lines with a space,
            // keep blank lines as paragraph breaks, and keep lines with extra leading indent literal.
            const out = [];
            for (let i = 0; i < stripped.length; i++) {
                const cur = stripped[i];
                if (i === 0) {
                    out.push(cur);
                    continue;
                }
                const prev = stripped[i - 1];
                const curIndented = /^[ \t]/.test(cur);
                const prevIndented = /^[ \t]/.test(prev);
                if (cur === '') {
                    out.push('\n');
                } else if (prev === '') {
                    out.push(cur);
                } else if (curIndented || prevIndented) {
                    out.push('\n' + cur);
                } else {
                    out.push(' ' + cur);
                }
            }
            body = out.join('');
        }

        if (!body.trim()) {
            throw new Error(`Empty "description" in frontmatter of ${fileLabel}`);
        }
        if (chomp === '-') return body;
        if (chomp === '+') return body + '\n'.repeat(1 + trailingBlanks);
        return body + '\n';
    }

    // Quoted single-line scalar
    if ((rawValue.startsWith('"') && rawValue.endsWith('"')) ||
        (rawValue.startsWith("'") && rawValue.endsWith("'"))) {
        let val;
        if (rawValue.startsWith('"')) {
            try {
                val = JSON.parse(rawValue);
            } catch {
                val = rawValue.slice(1, -1);
            }
        } else {
            val = rawValue.slice(1, -1).replace(/''/g, "'");
        }
        if (!val.trim()) {
            throw new Error(`Empty "description" in frontmatter of ${fileLabel}`);
        }
        return val;
    }

    // Plain scalar (possibly spanning indented continuation lines)
    const parts = rawValue ? [rawValue] : [];
    for (let i = descIndex + 1; i < lines.length; i++) {
        const line = lines[i];
        if (line.trim() === '') break;
        if (!/^[ \t]/.test(line)) break;
        parts.push(line.trim());
    }
    const text = parts.join(' ').trim();
    if (!text) {
        throw new Error(`Empty "description" in frontmatter of ${fileLabel}`);
    }
    return text;
};

/** Parse hook JSON stdout and require a non-empty additionalContext string. */
const extractAdditionalContext = (stdout, label) => {
    let parsed;
    try {
        parsed = JSON.parse(stdout);
    } catch (err) {
        throw new Error(`${label} did not emit valid JSON: ${err.message}`);
    }
    const ctx = parsed && parsed.hookSpecificOutput && parsed.hookSpecificOutput.additionalContext;
    if (typeof ctx !== 'string' || ctx.length === 0) {
        throw new Error(`${label} emitted empty hookSpecificOutput.additionalContext`);
    }
    return ctx;
};

/**
 * Measure every session-resident context entry under `rootDir`.
 * Returns a sorted map of `{ [key]: { bytes, approxTokens } }`.
 */
const measureContext = (rootDir = DEFAULT_ROOT) => {
    requireBinary('jq');

    const root = path.resolve(rootDir);
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'hwip-context-budget-'));
    const homeDir = path.join(tmpDir, 'home');
    const stateRoot = path.join(tmpDir, 'state');
    const stateDir = path.join(stateRoot, 'hwip');
    const projectDir = path.join(tmpDir, 'project');

    try {
        fs.mkdirSync(homeDir, { recursive: true });
        fs.mkdirSync(stateDir, { recursive: true });
        fs.mkdirSync(projectDir, { recursive: true });

        const hash = cksumOf(projectDir);
        const nowSec = Math.floor(Date.now() / 1000);
        const resetState = () => {
            for (const name of fs.readdirSync(stateDir)) {
                fs.rmSync(path.join(stateDir, name), { recursive: true, force: true });
            }
        };

        const baseEnv = {
            HOME: homeDir,
            PATH: process.env.PATH || '/usr/bin:/bin',
            XDG_STATE_HOME: stateRoot,
            CLAUDE_PROJECT_DIR: projectDir,
        };

        const raw = {};
        const record = (key, text) => {
            const bytes = utf8Bytes(text);
            raw[key] = { bytes, approxTokens: approxTokens(bytes) };
        };

        // 1. SessionStart hook (hooks/hwip-setup.js)
        const setupHook = path.join(root, 'hooks', 'hwip-setup.js');
        const runSetup = (label, envExtra, setupState) => {
            resetState();
            if (setupState) setupState();
            const stdout = execFileSync(process.execPath, [setupHook], {
                env: { ...baseEnv, ...envExtra },
                input: '{}',
                encoding: 'utf8',
                stdio: ['pipe', 'pipe', 'pipe'],
            });
            record(label, extractAdditionalContext(stdout, label));
        };

        runSetup('hook:SessionStart:unconfigured', {});
        runSetup('hook:SessionStart:muted', { HWIP_API_KEY: 'test-key', HWIP_HOOK_ID: 'test-hook' }, () => {
            fs.writeFileSync(path.join(stateDir, `muted-${hash}`), '');
        });
        runSetup('hook:SessionStart:one-way-quiet', { HWIP_API_KEY: 'test-key' });
        runSetup('hook:SessionStart:one-way-normal', { HWIP_API_KEY: 'test-key' }, () => {
            fs.writeFileSync(path.join(stateDir, `pushmode-${hash}`), 'normal\n');
        });
        runSetup('hook:SessionStart:normal-quiet', { HWIP_API_KEY: 'test-key', HWIP_HOOK_ID: 'test-hook' });
        runSetup('hook:SessionStart:normal-normal', { HWIP_API_KEY: 'test-key', HWIP_HOOK_ID: 'test-hook' }, () => {
            fs.writeFileSync(path.join(stateDir, `pushmode-${hash}`), 'normal\n');
        });
        runSetup('hook:SessionStart:remote', { HWIP_API_KEY: 'test-key', HWIP_HOOK_ID: 'test-hook' }, () => {
            fs.writeFileSync(path.join(stateDir, `remote-active-${hash}`), `${nowSec}\n`);
        });

        // 2. UserPromptSubmit hook (hooks/hwip-remote.sh)
        const remoteHook = path.join(root, 'hooks', 'hwip-remote.sh');
        const runRemote = (label, payload, envExtra, setupState) => {
            resetState();
            if (setupState) setupState();
            const stdout = execFileSync('bash', [remoteHook], {
                env: { ...baseEnv, ...envExtra },
                input: JSON.stringify(payload),
                encoding: 'utf8',
                stdio: ['pipe', 'pipe', 'pipe'],
            });
            record(label, extractAdditionalContext(stdout, label));
        };

        const samplePrompt = 'check status';
        const sampleHash = sha256Of(samplePrompt);
        const sessionId = 'budget-check';

        runRemote(
            'hook:UserPromptSubmit:phone-first',
            { prompt: samplePrompt, session_id: sessionId },
            { HWIP_HOOK_ID: 'test-hook' },
            () => {
                fs.writeFileSync(path.join(stateDir, `remote-${hash}`), `${nowSec} ${sampleHash}\n`);
            }
        );
        runRemote(
            'hook:UserPromptSubmit:phone-repeat',
            { prompt: samplePrompt, session_id: sessionId },
            { HWIP_HOOK_ID: 'test-hook' },
            () => {
                fs.writeFileSync(path.join(stateDir, `remote-${hash}`), `${nowSec} ${sampleHash}\n`);
                fs.writeFileSync(path.join(stateDir, `remote-injected-${sessionId}`), '');
            }
        );
        runRemote(
            'hook:UserPromptSubmit:phone-one-way',
            { prompt: samplePrompt, session_id: sessionId },
            {},
            () => {
                fs.writeFileSync(path.join(stateDir, `remote-${hash}`), `${nowSec} ${sampleHash}\n`);
            }
        );
        runRemote(
            'hook:UserPromptSubmit:keyboard-exit',
            { prompt: 'typed at terminal', session_id: sessionId },
            { HWIP_HOOK_ID: 'test-hook' },
            () => {
                fs.writeFileSync(path.join(stateDir, `remote-active-${hash}`), `${nowSec}\n`);
            }
        );

        // 3. PostToolUse hook on hwip_ask (hooks/hwip-ask-result.js)
        const askResultHook = path.join(root, 'hooks', 'hwip-ask-result.js');
        resetState();
        const askResultOut = execFileSync(process.execPath, [askResultHook], {
            env: baseEnv,
            input: JSON.stringify({
                session_id: sessionId,
                hook_event_name: 'PostToolUse',
                tool_name: 'mcp__plugin_hwip_hwip__hwip_ask',
            }),
            encoding: 'utf8',
            stdio: ['pipe', 'pipe', 'pipe'],
        });
        record('hook:PostToolUse:ask-result', extractAdditionalContext(askResultOut, 'hook:PostToolUse:ask-result'));

        // 4. Skill descriptions (skills/*/SKILL.md)
        const skillsDir = path.join(root, 'skills');
        if (fs.existsSync(skillsDir)) {
            const dirs = fs.readdirSync(skillsDir, { withFileTypes: true })
                .filter((d) => d.isDirectory())
                .map((d) => d.name)
                .sort();
            for (const dir of dirs) {
                const skillFile = path.join(skillsDir, dir, 'SKILL.md');
                if (!fs.existsSync(skillFile)) continue;
                const content = fs.readFileSync(skillFile, 'utf8');
                const desc = parseSkillDescription(content, path.relative(root, skillFile));
                record(`skill:${dir}:description`, desc);
            }
        }

        // 5. Authoritative rule & system-memory docs
        for (const [key, relPath] of [
            ['doc:CORE_RULES.md', path.join('docs', 'CORE_RULES.md')],
            ['doc:CLAUDE.md', 'CLAUDE.md'],
        ]) {
            const fullPath = path.join(root, relPath);
            record(key, fs.readFileSync(fullPath, 'utf8'));
        }

        const entries = {};
        for (const key of Object.keys(raw).sort()) {
            entries[key] = raw[key];
        }
        return { tokenDivisor: TOKEN_DIVISOR, entries };
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
};

/**
 * Compare measured entries against baseline entries.
 * Returns lists of grown, shrunk, removed, and unchanged entries.
 */
const compareBudgets = (measuredEntries, baselineEntries) => {
    const grown = [];
    const shrunk = [];
    const removed = [];
    const unchanged = [];

    for (const key of Object.keys(measuredEntries).sort()) {
        const cur = measuredEntries[key];
        const base = baselineEntries[key];
        if (!Object.prototype.hasOwnProperty.call(baselineEntries, key)) {
            grown.push({
                key,
                baselineBytes: 0,
                measuredBytes: cur.bytes,
                deltaBytes: cur.bytes,
                baselineTokens: 0,
                measuredTokens: cur.approxTokens,
                deltaTokens: cur.approxTokens,
                isNew: true,
            });
            continue;
        }
        if (!base || typeof base.bytes !== 'number' || !Number.isInteger(base.bytes) || base.bytes < 0) {
            throw new Error(`Invalid baseline entry for "${key}": expected non-negative integer "bytes"`);
        }
        const deltaBytes = cur.bytes - base.bytes;
        const baseTokens = approxTokens(base.bytes);
        const deltaTokens = cur.approxTokens - baseTokens;
        if (deltaBytes > 0) {
            grown.push({
                key,
                baselineBytes: base.bytes,
                measuredBytes: cur.bytes,
                deltaBytes,
                baselineTokens: baseTokens,
                measuredTokens: cur.approxTokens,
                deltaTokens,
                isNew: false,
            });
        } else if (deltaBytes < 0) {
            shrunk.push({
                key,
                baselineBytes: base.bytes,
                measuredBytes: cur.bytes,
                deltaBytes,
                baselineTokens: baseTokens,
                measuredTokens: cur.approxTokens,
                deltaTokens,
            });
        } else {
            unchanged.push({ key, bytes: cur.bytes, approxTokens: cur.approxTokens });
        }
    }

    for (const key of Object.keys(baselineEntries).sort()) {
        if (!Object.prototype.hasOwnProperty.call(measuredEntries, key)) {
            const base = baselineEntries[key];
            const baseBytes = base && typeof base.bytes === 'number' ? base.bytes : 0;
            const baseTokens = approxTokens(baseBytes);
            removed.push({ key, baselineBytes: baseBytes, baselineTokens: baseTokens });
        }
    }

    return { grown, shrunk, removed, unchanged };
};

const parseArgs = (argv) => {
    const opts = { update: false, json: false, root: DEFAULT_ROOT, budget: DEFAULT_BUDGET };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        if (arg === '--update') {
            opts.update = true;
        } else if (arg === '--json') {
            opts.json = true;
        } else if (arg === '--root') {
            const val = argv[++i];
            if (!val) throw new Error('--root requires a directory path');
            opts.root = path.resolve(val);
        } else if (arg === '--budget') {
            const val = argv[++i];
            if (!val) throw new Error('--budget requires a file path');
            opts.budget = path.resolve(val);
        } else if (arg === '--help' || arg === '-h') {
            opts.help = true;
        } else {
            throw new Error(`Unknown option: ${arg}`);
        }
    }
    return opts;
};

const main = () => {
    let opts;
    try {
        opts = parseArgs(process.argv.slice(2));
    } catch (err) {
        console.error(`Error: ${err.message}`);
        console.error('Usage: node scripts/context-budget.js [--update] [--json] [--root <dir>] [--budget <file>]');
        process.exit(2);
    }

    if (opts.help) {
        console.log('Usage: node scripts/context-budget.js [--update] [--json] [--root <dir>] [--budget <file>]');
        process.exit(0);
    }

    let measured;
    try {
        measured = measureContext(opts.root);
    } catch (err) {
        console.error(`❌ Failed to measure agent context: ${err.message}`);
        process.exit(1);
    }

    if (opts.json) {
        process.stdout.write(JSON.stringify(measured, null, 2) + '\n');
        process.exit(0);
    }

    if (opts.update) {
        fs.writeFileSync(opts.budget, JSON.stringify(measured, null, 2) + '\n', 'utf8');
        const count = Object.keys(measured.entries).length;
        console.log(`✓ Updated ${path.relative(process.cwd(), opts.budget) || opts.budget} (${count} entries)`);
        for (const [key, val] of Object.entries(measured.entries)) {
            console.log(`  ${key}: ${val.bytes} bytes (~${val.approxTokens} tok)`);
        }
        process.exit(0);
    }

    let baseline;
    try {
        baseline = JSON.parse(fs.readFileSync(opts.budget, 'utf8'));
    } catch (err) {
        console.error(`❌ Cannot read budget baseline ${opts.budget}: ${err.message}`);
        console.error('Run "node scripts/context-budget.js --update" to generate it.');
        process.exit(1);
    }
    if (!baseline || typeof baseline.entries !== 'object' || baseline.entries === null || Array.isArray(baseline.entries)) {
        console.error(`❌ Invalid budget baseline format in ${opts.budget}: missing "entries" object.`);
        process.exit(1);
    }

    let diff;
    try {
        diff = compareBudgets(measured.entries, baseline.entries);
    } catch (err) {
        console.error(`❌ Invalid budget baseline ${opts.budget}: ${err.message}`);
        process.exit(1);
    }
    const { grown, shrunk, removed, unchanged } = diff;

    if (grown.length > 0) {
        console.error(`❌ Agent context budget exceeded (${grown.length} ${grown.length === 1 ? 'entry' : 'entries'} grew):`);
        for (const item of grown) {
            const tag = item.isNew ? ' [new]' : '';
            console.error(
                `  + ${item.key}${tag}: ${item.baselineBytes} -> ${item.measuredBytes} bytes (+${item.deltaBytes} B, ~${item.baselineTokens} -> ~${item.measuredTokens} tok, +${item.deltaTokens} tok)`
            );
        }
        console.error('');
        console.error('Trim the added text, or if the increase is intentional, run:');
        console.error('  node scripts/context-budget.js --update');
        console.error('and commit scripts/context-budget.json in the same PR so reviewers can see the delta.');
        process.exit(1);
    }

    if (shrunk.length > 0 || removed.length > 0) {
        for (const item of shrunk) {
            console.log(
                `↓ ${item.key}: ${item.baselineBytes} -> ${item.measuredBytes} bytes (${item.deltaBytes} B, ~${item.baselineTokens} -> ~${item.measuredTokens} tok)`
            );
        }
        for (const item of removed) {
            console.log(`↓ ${item.key}: ${item.baselineBytes} -> 0 bytes (removed)`);
        }
        console.log('ℹ️  Context shrank — run "node scripts/context-budget.js --update" to tighten the baseline.');
    }

    const totalEntries = unchanged.length + shrunk.length;
    console.log(`✓ Agent context budget OK (${totalEntries} entries checked, 0 grew)`);
    process.exit(0);
};

if (require.main === module) {
    main();
}

module.exports = {
    TOKEN_DIVISOR,
    approxTokens,
    parseSkillDescription,
    measureContext,
    compareBudgets,
};
