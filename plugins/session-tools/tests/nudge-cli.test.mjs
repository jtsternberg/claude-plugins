// nudge.mjs runs main() only when invoked as a script. That check has to survive
// the ways a plugin is really invoked: through a symlinked plugin dir, by a
// relative path, and from a path with a space in it.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const EMPTY = JSON.stringify({ runCount: 0, nudges: {} });
const SCRIPTS = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../scripts');

function run(script, cwd) {
	const home = fs.mkdtempSync(path.join(os.tmpdir(), 'nudge-home-'));
	try {
		const out = execFileSync('node', [script, 'show'], { cwd, env: { ...process.env, HOME: home }, encoding: 'utf8' });
		return out.trim() ? JSON.stringify(JSON.parse(out)) : '';
	} finally {
		fs.rmSync(home, { recursive: true, force: true });
	}
}

test('nudge.mjs runs its CLI through a symlinked dir, a relative path, and a spaced path', () => {
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'nudge cli '));
	try {
		const link = path.join(tmp, 'linked');
		fs.symlinkSync(SCRIPTS, link);
		assert.equal(run(path.join(link, 'nudge.mjs')), EMPTY, 'via symlink');
		assert.equal(run('nudge.mjs', SCRIPTS), EMPTY, 'relative');
		const spaced = path.join(tmp, 'with space');
		fs.mkdirSync(spaced);
		fs.copyFileSync(path.join(SCRIPTS, 'nudge.mjs'), path.join(spaced, 'nudge.mjs'));
		assert.equal(run(path.join(spaced, 'nudge.mjs')), EMPTY, 'spaced path');
	} finally {
		fs.rmSync(tmp, { recursive: true, force: true });
	}
});
