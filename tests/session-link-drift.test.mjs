// =============================================================================
// Repo-level drift guard for claude.ai session/share link resolution.
//
// Run: node --test tests/session-link-drift.test.mjs
//
// WHY THIS EXISTS
// session-tools (resolve() in scripts/lib/session-index.mjs) and hotline
// (hotline_claude_resolve_link in scripts/claude-config-dirs.sh) each map a
// claude.ai/code/session_<id> or cshk_<id> link to a local session through the
// transcript's bridge-session record. They are separate plugins installed
// independently, so neither can call the other; this test holds them to one
// contract: what counts as a link, the fork-copy guard, highest lastSequenceNum
// wins, and which candidates are reported as alternates.
// =============================================================================

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const INDEX = path.join(REPO, 'plugins/session-tools/scripts/lib/session-index.mjs');
const HOTLINE = path.join(REPO, 'plugins/hotline/scripts/claude-config-dirs.sh');

const X = '01DRIFTX'.padEnd(24, 'A');
const Y = '01DRIFTY'.padEnd(24, 'B');
const A = 'aaaaaaaa-0000-4000-8000-00000000000a';
const B = 'bbbbbbbb-0000-4000-8000-00000000000b';
const C = 'cccccccc-0000-4000-8000-00000000000c';
const D = 'dddddddd-0000-4000-8000-00000000000d';

const J = (o) => JSON.stringify(o);
const bridge = (sid, cse, seq) => J({ type: 'bridge-session', sessionId: sid, bridgeSessionId: `cse_${cse}`, lastSequenceNum: seq });
const turn = (sid) => J({ type: 'user', sessionId: sid, cwd: '/tmp/drift', message: { role: 'user', content: 'hi' } });

function corpus() {
	const home = fs.mkdtempSync(path.join(os.tmpdir(), 'linkdrift-'));
	const proj = path.join(home, '.claude', 'projects', '-tmp-drift');
	fs.mkdirSync(proj, { recursive: true });
	const write = (sid, lines) => fs.writeFileSync(path.join(proj, `${sid}.jsonl`), lines.join('\n') + '\n');
	write(A, [turn(A), bridge(A, X, 5), turn(A), bridge(A, X, 50)]);
	write(B, [turn(B), bridge(B, X, 20)]);
	// A fork carries its parent's records verbatim, seq included; it must not count.
	write(C, [turn(C), bridge(A, X, 999)]);
	write(D, [turn(D), bridge(D, Y, 3)]);
	return home;
}

function env(home) {
	const e = { ...process.env, HOME: home, CLAUDE_CONFIG_DIR: path.join(home, '.claude'), CODEX_HOME: path.join(home, '.codex') };
	delete e.AGENT_CLAUDE_CONFIG_DIRS;
	delete e.HOTLINE_CLAUDE_CONFIG_DIRS;
	delete e.CODEX_SESSIONS_DIR;
	return e;
}

// Both sides reduced to { kind: resolved|unresolved|not-a-link, id, alternates }.
function viaSessionTools(home, ref) {
	const script = `
		import { resolve, NoMatch } from ${J(INDEX)};
		try {
			const r = resolve(process.argv[1]);
			const id = r.file.split('/').pop().replace(/\\.jsonl$/, '');
			console.log(JSON.stringify({ kind: 'resolved', id, alternates: (r.alternates || []).map((a) => a.id).sort() }));
		} catch (e) {
			if (!(e instanceof NoMatch)) throw e;
			console.log(JSON.stringify({ kind: /claude\\.ai/.test(e.message) ? 'unresolved' : 'not-a-link' }));
		}`;
	const p = spawnSync(process.execPath, ['--input-type=module', '-e', script, ref], { env: env(home), encoding: 'utf8' });
	assert.equal(p.status, 0, p.stderr);
	return JSON.parse(p.stdout);
}

function viaHotline(home, ref) {
	const p = spawnSync('bash', ['-c', 'source "$1"; hotline_claude_resolve_link "$2"', 'drift', HOTLINE, ref], { env: env(home), encoding: 'utf8' });
	if (p.status === 1) return { kind: 'not-a-link' };
	if (p.status === 3) return { kind: 'unresolved' };
	assert.equal(p.status, 0, p.stderr);
	const note = p.stderr.match(/local session\(s\)([^;]*);/);
	const alternates = note ? note[1].trim().split(/\s+/).sort() : [];
	return { kind: 'resolved', id: p.stdout.trim(), alternates };
}

const CASES = [
	[`https://claude.ai/code/session_${X}`, { kind: 'resolved', id: A, alternates: [B] }],
	[`https://claude.ai/code/cshk_${X}2wtEp5rB3DFTNAbNWzsPZa?x=1#y`, { kind: 'resolved', id: A, alternates: [B] }],
	[`cse_${X}`, { kind: 'resolved', id: A, alternates: [B] }],
	[`session_${Y}`, { kind: 'resolved', id: D, alternates: [] }],
	[`https://claude.ai/code/session_${'01NOWHERE'.padEnd(24, 'Z')}`, { kind: 'unresolved' }],
	['https://claude.ai/code/session_01SHORT', { kind: 'unresolved' }],
	['session_notes', { kind: 'not-a-link' }],
];

test('session-tools and hotline resolve claude.ai links identically', () => {
	const home = corpus();
	try {
		for (const [ref, want] of CASES) {
			assert.deepEqual(viaSessionTools(home, ref), want, `session-tools: ${ref}`);
			assert.deepEqual(viaHotline(home, ref), want, `hotline: ${ref}`);
		}
	} finally {
		fs.rmSync(home, { recursive: true, force: true });
	}
});
