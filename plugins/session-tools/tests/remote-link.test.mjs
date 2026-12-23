// claude.ai Remote Control links (session_/cshk_ URLs, bare session_/cshk_/cse_
// ids) resolve through the bridge-session records Claude Code writes into the
// local transcript. Fixtures live in a scratch HOME; real env vars are restored.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { resolve, NoMatch, _setScanChunk } from '../scripts/lib/session-index.mjs';

const VARS = ['HOME', 'CLAUDE_CONFIG_DIR', 'AGENT_CLAUDE_CONFIG_DIRS', 'CODEX_HOME', 'CODEX_SESSIONS_DIR'];
const ID24 = '01JNTCC2PnbjqNxvsrtuor3a';
const SHARE_TAIL = 'Zz9Yy8Xx7Ww6Vv5Uu4Tt3S';

function sandbox(t) {
	const saved = Object.fromEntries(VARS.map(v => [v, process.env[v]]));
	t.after(() => {
		for (const v of VARS) {
			if (saved[v] === undefined) delete process.env[v]; else process.env[v] = saved[v];
		}
	});
	const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'st-remote-')));
	t.after(() => fs.rmSync(home, { recursive: true, force: true }));
	process.env.HOME = home;
	delete process.env.CLAUDE_CONFIG_DIR;
	delete process.env.AGENT_CLAUDE_CONFIG_DIRS;
	delete process.env.CODEX_SESSIONS_DIR;
	process.env.CODEX_HOME = path.join(home, '.codex');
	return home;
}

const bridge = (sessionId, seq, id24 = ID24) =>
	({ type: 'bridge-session', sessionId, bridgeSessionId: `cse_${id24}`, lastSequenceNum: seq });

/** Write a transcript whose lines are `records`, padded with ordinary turns. */
function transcript(configDir, id, records, { mtime } = {}) {
	const dir = path.join(configDir, 'projects', '-tmp-ws');
	fs.mkdirSync(dir, { recursive: true });
	const file = path.join(dir, `${id}.jsonl`);
	const lines = [{ type: 'user', cwd: '/tmp/ws', sessionId: id, message: { role: 'user', content: 'hi' } }, ...records];
	fs.writeFileSync(file, lines.map(r => JSON.stringify(r)).join('\n') + '\n');
	if (mtime) fs.utimesSync(file, mtime, mtime);
	return file;
}

const A = 'aaaaaaaa-1111-2222-3333-444444444444';
const B = 'bbbbbbbb-1111-2222-3333-444444444444';

test('every link form resolves to the transcript carrying the bridge record', (t) => {
	const home = sandbox(t);
	const file = transcript(path.join(home, '.claude'), A, [bridge(A, 0), bridge(A, 7)]);
	const forms = [
		`https://claude.ai/code/session_${ID24}`,
		`https://claude.ai/code/session_${ID24}/`,
		`https://claude.ai/code/session_${ID24}?foo=bar#frag`,
		`http://www.claude.ai/code/cshk_${ID24}${SHARE_TAIL}`,
		`https://claude.ai/code/cshk_${ID24}${SHARE_TAIL}`,
		`session_${ID24}`,
		`cshk_${ID24}${SHARE_TAIL}`,
		`cse_${ID24}`,
	];
	for (const f of forms) {
		const r = resolve(f);
		assert.equal(r.file, file, f);
		assert.equal(r.how, 'remote-link', f);
		assert.deepEqual(r.alternates, [], f);
	}
});

test('a claude.ai URL with an id shorter than 24 chars is rejected as NoMatch', (t) => {
	sandbox(t);
	assert.throws(() => resolve('https://claude.ai/code/session_01JNTCC2Pnbj'), (e) => e instanceof NoMatch && /24/.test(e.message));
	assert.throws(() => resolve('https://claude.ai/code/cshk_short'), (e) => e instanceof NoMatch && /24/.test(e.message));
});

test('a bare short session_/cshk_/cse_ target falls through to slug/title', (t) => {
	const home = sandbox(t);
	const fa = transcript(path.join(home, '.claude'), A, [{ type: 'custom-title', customTitle: 'session_notes' }]);
	const r = resolve('session_notes');
	assert.equal(r.file, fa);
	assert.equal(r.how, 'name');
	for (const bare of ['cshk_short', 'cse_x']) {
		assert.throws(() => resolve(bare), (e) => e instanceof NoMatch && !/24/.test(e.message), bare);
	}
});

test('a link spanning several local sessions picks the highest lastSequenceNum, lists the rest', (t) => {
	const home = sandbox(t);
	const now = Date.now() / 1000;
	// B is newer on disk but A got further into the remote session.
	const fa = transcript(path.join(home, '.claude'), A, [bridge(A, 3), bridge(A, 900)], { mtime: now - 3600 });
	const fb = transcript(path.join(home, '.claude'), B, [bridge(B, 0), bridge(B, 40)], { mtime: now });
	const r = resolve(`session_${ID24}`);
	assert.equal(r.file, fa);
	assert.equal(r.alternates.length, 1);
	assert.equal(r.alternates[0].file, fb);
	assert.equal(r.alternates[0].id, B);
	assert.equal(r.alternates[0].lastSequenceNum, 40);
});

test('equal lastSequenceNum falls back to newest mtime', (t) => {
	const home = sandbox(t);
	const now = Date.now() / 1000;
	transcript(path.join(home, '.claude'), A, [bridge(A, 5)], { mtime: now - 3600 });
	const fb = transcript(path.join(home, '.claude'), B, [bridge(B, 5)], { mtime: now });
	assert.equal(resolve(`cse_${ID24}`).file, fb);
});

test('a bridge record copied into a fork (sessionId != file id) does not count', (t) => {
	const home = sandbox(t);
	const fa = transcript(path.join(home, '.claude'), A, [bridge(A, 10)]);
	// B is a fork of A: its history carries A's bridge records, with a higher seq.
	transcript(path.join(home, '.claude'), B, [bridge(A, 10), bridge(A, 9999)]);
	const r = resolve(`session_${ID24}`);
	assert.equal(r.file, fa);
	assert.deepEqual(r.alternates, []);
});

test('only a forked copy present → NoMatch', (t) => {
	const home = sandbox(t);
	transcript(path.join(home, '.claude'), B, [bridge(A, 10)]);
	assert.throws(() => resolve(`session_${ID24}`), NoMatch);
});

test('subagent transcripts are not scanned', (t) => {
	const home = sandbox(t);
	const sub = path.join(home, '.claude', 'projects', '-tmp-ws', A, 'subagents');
	fs.mkdirSync(sub, { recursive: true });
	fs.writeFileSync(path.join(sub, `${A}.jsonl`), JSON.stringify(bridge(A, 1)) + '\n');
	assert.throws(() => resolve(`session_${ID24}`), NoMatch);
});

test('no match says links resolve only for transcripts on this machine', (t) => {
	const home = sandbox(t);
	transcript(path.join(home, '.claude'), A, [bridge(A, 1, 'ZZZZZZZZZZZZZZZZZZZZZZZZ')]);
	assert.throws(() => resolve(`https://claude.ai/code/session_${ID24}`),
		(e) => e instanceof NoMatch && /this machine/.test(e.message));
});

test('links resolve across config dirs', (t) => {
	const home = sandbox(t);
	const now = Date.now() / 1000;
	transcript(path.join(home, '.claude'), A, [bridge(A, 2)], { mtime: now });
	const fb = transcript(path.join(home, '.claude-alt'), B, [bridge(B, 50)], { mtime: now - 60 });
	assert.equal(resolve(`session_${ID24}`).file, path.join(home, '.claude', 'projects', '-tmp-ws', `${A}.jsonl`));
	process.env.AGENT_CLAUDE_CONFIG_DIRS = path.join(home, '.claude-alt');
	const r = resolve(`session_${ID24}`);
	assert.equal(r.file, fb);
	assert.equal(r.alternates.length, 1);
});

test('a non-link target still goes through the normal tiers', (t) => {
	const home = sandbox(t);
	const fa = transcript(path.join(home, '.claude'), A, []);
	assert.equal(resolve(A).file, fa);
	assert.equal(resolve('aaaaaaaa').how, 'id-prefix');
});

test('records straddling scan-chunk boundaries are read; the highest seq in a later chunk wins', (t) => {
	const home = sandbox(t);
	_setScanChunk(37); // smaller than one record line, so every record straddles a boundary
	t.after(() => _setScanChunk());
	const now = Date.now() / 1000;
	const filler = Array.from({ length: 50 }, (_, i) =>
		({ type: 'assistant', message: { role: 'assistant', content: `ünïcödé filler ${i} — ✓` } }));
	const fa = transcript(path.join(home, '.claude'), A, [bridge(A, 1), ...filler, bridge(A, 500), ...filler], { mtime: now - 3600 });
	transcript(path.join(home, '.claude'), B, [bridge(B, 300)], { mtime: now });
	const r = resolve(`session_${ID24}`);
	assert.equal(r.file, fa);
	assert.equal(r.alternates[0].lastSequenceNum, 300);
});
