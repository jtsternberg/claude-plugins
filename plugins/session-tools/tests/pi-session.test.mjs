// pi sessions (pi 1.9.1): <session-dir>/<cwd-slug>/<ISO-timestamp>_<id>.jsonl.
// Shape verified against pi's docs/session-format.md — type:"message" entries with the
// role nested under `message`, lowercase tool names, `path` as the file argument, and
// skill/@file content injected as USER messages inside <skill>/<file> envelopes.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

import { parseTranscript, deriveSignals } from '../scripts/lib/transcript.mjs';
import { resolve } from '../scripts/lib/session-index.mjs';

const cli = path.resolve('plugins/session-tools/scripts/export-session.mjs');
const SID = '01a2666f-5302-77d7-b9ab-23fac3987b6f';

const VARS = ['HOME', 'CLAUDE_CONFIG_DIR', 'AGENT_CLAUDE_CONFIG_DIRS', 'CODEX_HOME', 'CODEX_SESSIONS_DIR', 'PI_CODING_AGENT_SESSION_DIR'];

/** A scratch HOME with a pi session store; real env vars are restored. */
function sandbox(t) {
	const saved = Object.fromEntries(VARS.map(v => [v, process.env[v]]));
	const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'st-pi-')));
	t.after(() => {
		for (const v of VARS) {
			if (saved[v] === undefined) delete process.env[v]; else process.env[v] = saved[v];
		}
		fs.rmSync(home, { recursive: true, force: true });
	});
	process.env.HOME = home;
	delete process.env.PI_CODING_AGENT_SESSION_DIR;
	process.env.CLAUDE_CONFIG_DIR = path.join(home, '.claude');
	process.env.AGENT_CLAUDE_CONFIG_DIRS = '';
	process.env.CODEX_HOME = path.join(home, '.codex');
	process.env.CODEX_SESSIONS_DIR = path.join(home, '.codex', 'sessions');
	return home;
}

let seq = 0;
const entry = (message, extra = {}) => ({
	type: 'message', id: 'e' + (++seq), parentId: null,
	timestamp: '2026-12-11T18:50:00.000Z', message, ...extra,
});
const header = (id = SID, cwd = '/tmp/piproj') => ({
	type: 'session', version: 3, id, timestamp: '2026-12-11T18:48:21.507Z', cwd,
});

/** Writes a pi session and returns its path. */
function writeSession(home, id, records, slug = '-tmp-piproj') {
	const dir = path.join(home, '.pi', 'agent', 'sessions', slug);
	fs.mkdirSync(dir, { recursive: true });
	const file = path.join(dir, `2026-12-11T18-48-21-507Z_${id}.jsonl`);
	fs.writeFileSync(file, records.map(r => JSON.stringify(r)).join('\n') + '\n');
	return file;
}

function fixture(id = SID) {
	return [
		header(id),
		entry({ role: 'system', content: '', sections: { preamble: 'SYSTEM PROMPT' }, toolsAdded: [], timestamp: 1 }),
		entry({ role: 'user', content: [{ type: 'text', text: '<skill name="x" location="/tmp/x">SKILL BODY</skill>do the thing' }], timestamp: 2 }),
		entry({ role: 'user', content: [{ type: 'text', text: '<file name="/tmp/a.txt">FILE BODY</file>' }], timestamp: 3 }),
		entry({
			role: 'assistant', api: 'anthropic', provider: 'anthropic', model: 'm', stopReason: 'toolUse', timestamp: 4,
			content: [
				{ type: 'thinking', thinking: 'THINKING BODY' },
				{ type: 'text', text: 'Found it.' },
				{ type: 'toolCall', id: 'call_1', name: 'bash', arguments: { command: 'git commit -m wip' } },
				{ type: 'toolCall', id: 'call_2', name: 'edit', arguments: { path: '/tmp/piproj/a.mjs', edits: [] } },
			],
		}),
		entry({ role: 'toolResult', toolCallId: 'call_1', toolName: 'bash', isError: false, content: [{ type: 'text', text: 'OUTPUT BODY' }], timestamp: 5 }),
		entry({ role: 'toolResult', toolCallId: 'call_2', toolName: 'edit', isError: true, content: [{ type: 'text', text: 'boom: no such file' }], timestamp: 6 }),
		{ type: 'model_change', id: 'm1', parentId: null, timestamp: '2026-12-11T18:52:00.000Z', provider: 'anthropic', modelId: 'claude-sonnet-4-5' },
		{ type: 'compaction', id: 'c1', parentId: null, timestamp: '2026-12-11T18:53:00.000Z', summary: 'SUMMARY TEXT', firstKeptEntryId: 'e1', tokensBefore: 50000 },
		{ type: 'session_info', id: 's1', parentId: null, timestamp: '2026-12-11T18:54:00.000Z', name: 'Pi Session Name' },
	];
}

test('pi: identity comes from the header, the name from session_info', (t) => {
	const home = sandbox(t);
	const file = writeSession(home, SID, fixture());
	const { meta } = parseTranscript(file);
	assert.equal(meta.harness, 'pi');
	assert.equal(meta.sessionId, SID);
	assert.equal(meta.cwd, '/tmp/piproj', 'cwd read out of the header, not decoded from the slug');
	assert.equal(meta.title, 'Pi Session Name');
	assert.equal(meta.version, null, 'session-format version 3 is not a CLI version');
	assert.equal(meta.startedAt, '2026-12-11T18:48:21.507Z');
	assert.equal(meta.lastAt, '2026-12-11T18:54:00.000Z', 'last entry timestamp — pi has no sessionId-bearing records');
});

test('pi: conversation survives, harness-injected skill and file bodies do not', (t) => {
	const home = sandbox(t);
	const { entries } = parseTranscript(writeSession(home, SID, fixture()));
	const all = entries.map(e => e.text || '').join('\n');
	assert.match(all, /do the thing/);
	assert.match(all, /Found it\./);
	for (const leak of ['SKILL BODY', 'FILE BODY', 'OUTPUT BODY', 'SYSTEM PROMPT', 'THINKING BODY']) {
		assert.ok(!all.includes(leak), `leaked ${leak}`);
	}
	// The skill envelope's text is the user's prompt, not the skill body.
	assert.equal(entries.find(e => e.role === 'user').text, 'do the thing');
	// A message that was nothing but an attachment is dropped entirely.
	assert.equal(entries.filter(e => e.role === 'user').length, 1);
});

test('pi: tool calls become labelled tool uses; only errors keep output on a digest read', (t) => {
	const home = sandbox(t);
	const { entries } = parseTranscript(writeSession(home, SID, fixture()));
	const asst = entries.find(e => e.role === 'assistant');
	assert.deepEqual(asst.toolUses.map(u => u.label), ['bash: git commit -m wip', 'edit: /tmp/piproj/a.mjs']);
	assert.equal(asst.stopReason, 'tool_use', 'pi spells it toolUse; tail logic reads Claude spelling');

	const signals = deriveSignals(entries);
	assert.deepEqual(signals.files, ['/tmp/piproj/a.mjs'], "pi's file tools name the argument `path`");
	assert.deepEqual(signals.notableCommands, ['git commit -m wip']);
	assert.equal(signals.errorCount, 1);
	assert.match(signals.errors[0], /boom/);
	assert.match(signals.compaction.text, /SUMMARY TEXT/);

	assert.equal(parseTranscript(writeSession(home, 'other-id-0000', fixture('other-id-0000'))).entries.find(e => e.kind === 'tool_result').text, '');
});

test('pi: archive fidelity keeps tool output and a user-run bash command', (t) => {
	const home = sandbox(t);
	const records = [
		header(),
		entry({ role: 'user', content: 'run it', timestamp: 1 }),
		entry({ role: 'bashExecution', command: 'echo hi', output: 'hi', exitCode: 0, timestamp: 2 }),
		entry({
			role: 'assistant', api: 'a', provider: 'p', model: 'm', stopReason: 'stop', timestamp: 3,
			content: [{ type: 'toolCall', id: 'call_9', name: 'bash', arguments: { command: 'ls' } }],
		}),
		entry({ role: 'toolResult', toolCallId: 'call_9', toolName: 'bash', isError: false, content: [{ type: 'text', text: 'KEPT OUTPUT' }], timestamp: 4 }),
	];
	const { entries } = parseTranscript(writeSession(home, SID, records), { archive: true });
	assert.match(entries.find(e => e.kind === 'command').text, /^!echo hi/);
	assert.match(entries.find(e => e.kind === 'tool_result').text, /KEPT OUTPUT/);

	// A catch-up read drops the user-run command, as it drops Claude's slash commands.
	const digestRead = parseTranscript(writeSession(home, 'p2-0000', records.map(r => r === records[0] ? header('p2-0000') : r))).entries;
	assert.equal(digestRead.some(e => e.kind === 'command'), false);
});

test('pi: resolves by id and id prefix out of a scratch session dir', (t) => {
	const home = sandbox(t);
	const file = writeSession(home, SID, fixture());
	assert.equal(resolve(SID).file, file);
	assert.equal(resolve(SID.slice(0, 8)).how, 'id-prefix');
	// An explicit session dir wins over the default, as --session-dir does for pi.
	process.env.PI_CODING_AGENT_SESSION_DIR = path.join(home, 'elsewhere');
	assert.throws(() => resolve(SID), /No session matches/);
});

test('pi: the CLI digests a session found by id, labelling its turns Pi', (t) => {
	const home = sandbox(t);
	const records = [
		header(),
		entry({ role: 'user', content: [{ type: 'text', text: '<skill name="s" location="/l">SKILL BODY</skill>why is the build red' }], timestamp: 1 }),
		entry({
			role: 'assistant', api: 'a', provider: 'p', model: 'm', stopReason: 'stop', timestamp: 2,
			content: [
				{ type: 'text', text: 'It is a flaky test.' },
				{ type: 'toolCall', id: 'call_1', name: 'bash', arguments: { command: 'git log -1' } },
			],
		}),
		entry({ role: 'assistant', api: 'a', provider: 'p', model: 'm', stopReason: 'stop', timestamp: 3, content: [{ type: 'text', text: 'Want me to rerun it?' }] }),
	];
	writeSession(home, SID, records);
	const env = { ...process.env, HOME: home, CLAUDE_CONFIG_DIR: path.join(home, '.claude'), AGENT_CLAUDE_CONFIG_DIRS: '', CODEX_HOME: path.join(home, '.codex'), CODEX_SESSIONS_DIR: path.join(home, '.codex', 'sessions'), PI_CODING_AGENT_SESSION_DIR: '' };
	const r = spawnSync(process.execPath, [cli, SID.slice(0, 8), '--format', 'digest', '--no-judge', '--no-beads'], { encoding: 'utf8', env });
	assert.equal(r.status, 0, r.stderr);
	assert.match(r.stdout, /\*\*Pi:\*\*/, 'pi turns are not labelled Claude');
	assert.match(r.stdout, /why is the build red/);
	assert.match(r.stdout, /BLOCKED ON YOU/);
	assert.ok(!r.stdout.includes('SKILL BODY'));

	const json = spawnSync(process.execPath, [cli, SID, '--format', 'json', '--no-judge', '--no-beads'], { encoding: 'utf8', env });
	assert.equal(json.status, 0, json.stderr);
	assert.equal(JSON.parse(json.stdout).meta.harness, 'pi');
});
