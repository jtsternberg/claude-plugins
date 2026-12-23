// Transcripts too big to load: the digest reads back from the end and stops, and every
// other format goes line by line. Bounds are injected, so the fixtures stay small.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

import { parseTranscript, deriveSignals } from '../scripts/lib/transcript.mjs';
import { linesBackward, linesForward } from '../scripts/lib/jsonl.mjs';
import { formatDigest } from '../scripts/lib/format.mjs';

const cli = path.resolve('plugins/session-tools/scripts/export-session.mjs');
const SID = 'b16b00b5-0000-4000-8000-000000000001';
const KB = 1024;

const at = (min) => new Date(Date.UTC(2026, 6, 1, 0, min)).toISOString();
const base = (min) => ({ sessionId: SID, cwd: '/tmp/big', timestamp: at(min) });
const user = (min, content, extra = {}) => ({ ...base(min), type: 'user', message: { role: 'user', content }, ...extra });
const asst = (min, text, tools = []) => ({
	...base(min), type: 'assistant',
	message: { role: 'assistant', stop_reason: 'end_turn', content: [{ type: 'text', text }, ...tools.map(([name, input], i) => ({ type: 'tool_use', id: `t${min}-${i}`, name, input }))] },
});
const compact = (min, text) => user(min, text, { isCompactSummary: true });
const pad = (kb) => ({ type: 'attachment', sessionId: SID, blob: 'x'.repeat(kb * KB) });
const title = (customTitle) => ({ type: 'custom-title', customTitle, sessionId: SID });

function write(t, records, name = `${SID}.jsonl`) {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'st-large-'));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
	const file = path.join(dir, name);
	fs.writeFileSync(file, records.map(r => JSON.stringify(r)).join('\n') + '\n');
	return file;
}

/** Counts bytes actually read from disk, and fails any whole-file load of a transcript. */
function meter(t) {
	const count = { bytes: 0 };
	const { readSync, readFileSync } = fs;
	t.mock.method(fs, 'readSync', (...args) => { const n = readSync(...args); count.bytes += n; return n; });
	t.mock.method(fs, 'readFileSync', (f, ...rest) => {
		assert.ok(!String(f).endsWith('.jsonl'), 'loaded a transcript whole');
		return readFileSync(f, ...rest);
	});
	return count;
}

const digest = (parsed, window) => formatDigest({ ...parsed, signals: deriveSignals(parsed.entries) }, { window });
const BOUNDS = { minBytes: 64 * KB, maxBytes: 512 * KB };
const small = { chunkBytes: 16 * KB };

test('a digest read stops once it has the last compaction and a full window', (t) => {
	const file = write(t, [
		title('Old name'),
		user(0, 'the very first ask'),
		asst(1, 'early', [['Edit', { file_path: '/tmp/big/early.js' }]]),
		compact(2, 'FIRST SUMMARY'),
		...Array.from({ length: 40 }, () => pad(100)),
		compact(100, 'LAST SUMMARY'),
		title('New name'),
		...Array.from({ length: 6 }, (_, i) => [user(110 + i, `ask ${i}`), asst(110 + i, `answer ${i}`, [['Edit', { file_path: `/tmp/big/late${i}.js` }]])]).flat(),
		pad(70),
		asst(130, 'Ship it?'),
	]);
	const count = meter(t);
	const parsed = parseTranscript(file, { ...small, tail: { turns: 4, ...BOUNDS } });
	const size = fs.statSync(file).size;
	assert.ok(size > 4000 * KB);
	assert.ok(count.bytes < 600 * KB, `read ${count.bytes} of ${size} bytes`);

	const signals = deriveSignals(parsed.entries);
	assert.equal(signals.tail.state, 'blocked');
	assert.equal(signals.compaction.text, 'LAST SUMMARY');
	assert.equal(parsed.meta.startedAt, at(0), 'start time comes from the head');
	assert.equal(parsed.meta.title, 'New name');

	const out = digest(parsed, 4);
	assert.match(out, /\*\*partial read\*\* only the last \d+ KB, since 2026-07-01 01:40/);
	assert.match(out, /turns \(6 from you\) in the part read/);
	assert.match(out, /## Files touched \(6 in the part read\)/);
	assert.doesNotMatch(out, /early\.js/);
});

test('a compaction near the end does not stop the read before the window is full', (t) => {
	const file = write(t, [
		user(0, 'first'),
		...Array.from({ length: 10 }, () => pad(100)),
		...Array.from({ length: 5 }, (_, i) => user(10 + i, `older ask number ${i}`)),
		pad(100),
		compact(50, 'SUMMARY'),
		user(51, 'newest ask'),
	]);
	const { entries, meta } = parseTranscript(file, { ...small, tail: { turns: 4, ...BOUNDS } });
	assert.deepEqual(entries.filter(e => e.role === 'user').map(e => e.text), ['older ask number 2', 'older ask number 3', 'older ask number 4', 'newest ask']);
	assert.ok(meta.partialRead);
});

test('a session that never compacted stops at the byte cap and says it found no summary', (t) => {
	const file = write(t, [title('Head name'), user(0, 'first'), ...Array.from({ length: 40 }, () => pad(100)), user(9, 'last ask')]);
	const count = meter(t);
	const parsed = parseTranscript(file, { ...small, tail: { turns: 12, ...BOUNDS } });
	assert.ok(count.bytes < 1000 * KB, `read ${count.bytes} bytes`);
	assert.match(digest(parsed, 12), /no compaction summary was found/);
	assert.equal(parsed.meta.title, 'Head name', 'falls back to the title at the start');
});

test('the byte cap yields when it has found no turn at all', (t) => {
	const file = write(t, [user(0, 'the only ask'), ...Array.from({ length: 20 }, () => pad(100))]);
	const { entries, meta } = parseTranscript(file, { ...small, tail: { turns: 12, ...BOUNDS } });
	assert.deepEqual(entries.map(e => e.text), ['the only ask']);
	assert.equal(meta.partialRead, null);
});

test('a session under the minimum is read whole and its totals are unlabelled', (t) => {
	const file = write(t, [user(0, 'first'), compact(1, 'SUMMARY'), ...Array.from({ length: 20 }, (_, i) => user(2 + i, `ask number ${i}`))]);
	const parsed = parseTranscript(file, { tail: { turns: 2 } });
	assert.equal(parsed.meta.partialRead, null);
	const out = digest(parsed, 2);
	assert.match(out, /21 turns \(21 from you\) · transcript/);
	assert.doesNotMatch(out, /part read|partial read/);
});

test('without `tail`, the whole session is streamed and never loaded as one string', (t) => {
	const file = write(t, [user(0, 'first'), compact(1, 'SUMMARY'), ...Array.from({ length: 20 }, () => pad(100)), user(3, 'last')]);
	meter(t);
	const { entries, meta } = parseTranscript(file, small);
	assert.deepEqual(entries.map(e => e.text), ['first', 'SUMMARY', 'last']);
	assert.equal(meta.partialRead, null);
});

test('both readers rebuild lines and multibyte characters split across chunks', (t) => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'st-lines-'));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
	const file = path.join(dir, 'x.jsonl');
	for (const body of ['é🛟 one\n\n二 two\nlast', 'é🛟 one\n二\n', '\n', '', 'x']) {
		fs.writeFileSync(file, body);
		const want = body.split('\n');
		if (want.at(-1) === '') want.pop();
		for (const chunkBytes of [1, 2, 3, 5, 1000]) {
			const back = [...linesBackward(file, { chunkBytes })];
			assert.deepEqual(back.map(l => l.text).reverse().filter(Boolean), want.filter(Boolean), `backward, ${chunkBytes}`);
			for (const l of back) assert.equal(Buffer.from(body).subarray(l.start, l.start + Buffer.byteLength(l.text)).toString(), l.text);
			assert.deepEqual([...linesForward(file, { chunkBytes })].map(l => l.text), want, `forward, ${chunkBytes}`);
		}
	}
});

test('pi: a partial read follows the active branch and skips the abandoned one', (t) => {
	const msg = (id, parentId, text) => ({ type: 'message', id, parentId, timestamp: at(5), message: { role: 'user', content: text } });
	const file = write(t, [
		{ type: 'session', version: 3, id: 'pi-1', timestamp: at(0), cwd: '/tmp/pi' },
		msg('a', null, 'root ask'),
		...Array.from({ length: 20 }, () => pad(100)),
		msg('b', 'a', 'kept ask'),
		{ type: 'compaction', id: 'c', parentId: 'b', timestamp: at(6), summary: 'PI SUMMARY' },
		msg('d', 'c', 'before the fork'),
		msg('x', 'd', 'abandoned ask'),
		pad(100),
		msg('e', 'd', 'after the fork'),
	]);
	const { entries, meta } = parseTranscript(file, { ...small, tail: { turns: 3, ...BOUNDS } });
	assert.deepEqual(entries.map(e => e.text), ['kept ask', 'PI SUMMARY', 'before the fork', 'after the fork']);
	assert.equal(meta.startedAt, at(0));
	assert.equal(meta.cwd, '/tmp/pi');
	assert.ok(meta.partialRead);
});

test('codex: a partial read still takes its identity from the head record', (t) => {
	const msg = (text) => ({ type: 'response_item', timestamp: at(5), payload: { type: 'message', role: 'user', content: [{ type: 'input_text', text }] } });
	const file = write(t, [
		{ type: 'session_meta', timestamp: at(0), payload: { id: 'codex-1', cwd: '/tmp/codex' } },
		msg('first'), ...Array.from({ length: 20 }, () => pad(100)), msg('last'),
	]);
	const { entries, meta } = parseTranscript(file, { ...small, tail: { turns: 3, ...BOUNDS } });
	assert.deepEqual(entries.map(e => e.text), ['last']);
	assert.equal(meta.sessionId, 'codex-1');
	assert.equal(meta.startedAt, at(0));
	assert.ok(meta.partialRead);
});

test('the CLI bounds only the digest; text still covers the whole session', (t) => {
	// Just over the shipped TAIL_MIN_BYTES: this is the one case that proves the CLI asks
	// for a bounded read, so it cannot inject smaller bounds.
	const file = write(t, [
		user(0, 'the very first ask'), ...Array.from({ length: 34 }, () => pad(1024)),
		compact(5, 'SUMMARY'), ...Array.from({ length: 12 }, (_, i) => user(6 + i, `late ask number ${i}`)),
	]);
	const home = path.dirname(file);
	const env = { ...process.env, HOME: home, CLAUDE_CONFIG_DIR: path.join(home, '.claude'), AGENT_CLAUDE_CONFIG_DIRS: '' };
	const run = (format) => spawnSync(process.execPath, [cli, file, '--format', format, '--no-judge', '--no-beads'], { encoding: 'utf8', env });
	const d = run('digest');
	assert.equal(d.status, 0, d.stderr);
	assert.match(d.stdout, /\*\*partial read\*\*/);
	assert.doesNotMatch(d.stdout, /the very first ask/);
	const text = run('text');
	assert.equal(text.status, 0, text.stderr);
	assert.match(text.stdout, /the very first ask/);
	assert.match(text.stdout, /late ask number 11/);
});
