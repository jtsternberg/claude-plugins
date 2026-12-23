// =============================================================================
// session-index.mjs — resolve a session id, id-prefix, slug, or title to its
// transcript file.
//
// Two tiers, deliberately (plus a claude.ai-link pre-tier, see resolveRemoteLink):
//   1. ID / ID-prefix  → directory scan only. ~67 readdirs, no file reads, no
//      index build. This is the hot path and must stay instant.
//   2. name / slug / title → needs a cached index, since slugs and titles live
//      INSIDE the files. Built by reading only the head + tail of each file.
//
// Claude filenames are session IDs; Codex rollout filenames end in the ID; pi
// filenames are <ISO-timestamp>_<session-id>. Duplicate IDs across distinct files
// are reported as ambiguous.
// The encoded-cwd dir name is lossy (every non-alphanumeric collapses to '-'),
// so cwd is always read OUT of the transcript, never decoded from the dir name.
// =============================================================================

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { projectsRoots, piSessionsRoot, titleOf } from './transcript.mjs';

// Resolved per call, so it follows the caller's HOME (tests run under a sandbox one).
const indexPath = () => path.join(os.homedir(), '.claude', '.catchup-index.json');
const EDGE_BYTES = 32 * 1024;
// Entries are reused until their file changes, so a change to what describeFile
// extracts must bump this or finished sessions keep the old answer forever.
const INDEX_VERSION = 2;

function projectDirs() {
	return projectsRoots().flatMap(root => {
		try {
			return fs.readdirSync(root, { withFileTypes: true })
				.filter(d => d.isDirectory())
				.map(d => path.join(root, d.name));
		} catch { return []; }
	});
}

/** Session transcripts only: <projects>/<dir>/<id>.jsonl. Never subagent files. */
function sessionFilesIn(dir) {
	try {
		return fs.readdirSync(dir, { withFileTypes: true })
			.filter(d => d.isFile() && d.name.endsWith('.jsonl') && d.name !== 'history.jsonl')
			.map(d => path.join(dir, d.name));
	} catch { return []; }
}

function codexFiles() {
	const root = process.env.CODEX_SESSIONS_DIR || path.join(process.env.CODEX_HOME || path.join(os.homedir(), '.codex'), 'sessions');
	const files = [];
	function walk(dir, depth) {
		if (depth > 3) return;
		let entries;
		try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
		for (const e of entries) {
			const p = path.join(dir, e.name);
			if (e.isDirectory() && /^\d+$/.test(e.name)) walk(p, depth + 1);
			else if (e.isFile() && /^rollout-.*-[0-9a-f-]{36}\.jsonl$/i.test(e.name)) files.push(p);
		}
	}
	walk(root, 0);
	return files;
}

/** pi sessions: <session-dir>/<cwd-slug>/<ISO-timestamp>_<id>.jsonl. */
function piFiles() {
	const root = piSessionsRoot();
	let dirs = [];
	try { dirs = fs.readdirSync(root, { withFileTypes: true }).filter(d => d.isDirectory()).map(d => path.join(root, d.name)); } catch { return []; }
	return dirs.flatMap(sessionFilesIn);
}

function sessionId(file) {
	const base = path.basename(file, '.jsonl');
	const codex = base.match(/^rollout-.*-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/i)?.[1];
	if (codex) return codex;
	// pi prefixes the filename with a timestamp; a custom --session-id may follow it.
	return base.replace(/^\d{4}-\d{2}-\d{2}T[\d-]+Z_/, '');
}

export function allSessionFiles() {
	return [...new Set([...projectDirs().flatMap(sessionFilesIn), ...codexFiles(), ...piFiles()])];
}

/** Read the first and last EDGE_BYTES of a file, returning complete lines only. */
function edgeLines(file, size) {
	const fd = fs.openSync(file, 'r');
	try {
		const headLen = Math.min(EDGE_BYTES, size);
		const head = Buffer.alloc(headLen);
		fs.readSync(fd, head, 0, headLen, 0);
		const headStr = head.toString('utf8');

		let tailStr = '';
		if (size > EDGE_BYTES) {
			const tailLen = Math.min(EDGE_BYTES, size);
			const tail = Buffer.alloc(tailLen);
			fs.readSync(fd, tail, 0, tailLen, size - tailLen);
			tailStr = tail.toString('utf8');
		}

		const headComplete = headStr.slice(0, Math.max(0, headStr.lastIndexOf('\n')));
		const tailComplete = tailStr.slice(tailStr.indexOf('\n') + 1);
		return [...headComplete.split('\n'), ...tailComplete.split('\n')].filter(l => l.trim());
	} finally { fs.closeSync(fd); }
}

/** Cheap per-file descriptor: identity + slug + title, without a full parse. */
export function describeFile(file) {
	let st;
	try { st = fs.statSync(file); } catch { return null; }
	const rec = {
		id: sessionId(file),
		file, cwd: null, gitBranch: null, slug: null, title: null,
		mtimeMs: st.mtimeMs, sizeBytes: st.size,
	};
	let lines = [];
	let aiTitle = null;
	try { lines = edgeLines(file, st.size); } catch { return rec; }
	for (const line of lines) {
		let o;
		try { o = JSON.parse(line); } catch { continue; }
		if (!o || typeof o !== 'object') continue;
		if (!rec.cwd && o.cwd) rec.cwd = o.cwd;
		if (o.type === 'session_meta') { rec.cwd ||= o.payload?.cwd || null; rec.gitBranch ||= o.payload?.git?.branch || null; }
		if (o.gitBranch) rec.gitBranch = o.gitBranch;
		if (o.slug) rec.slug = o.slug;
		// A name someone chose outranks a generated one, wherever each appears.
		if (o.type === 'ai-title') aiTitle = titleOf(o) || aiTitle;
		else rec.title = titleOf(o) || rec.title;
	}
	rec.title ||= aiTitle;
	return rec;
}

/** Load + refresh the index. Entries are invalidated per file by mtime. */
export function loadIndex({ refresh = true } = {}) {
	let cache = {};
	try {
		const saved = JSON.parse(fs.readFileSync(indexPath(), 'utf8'));
		if (saved.version === INDEX_VERSION) cache = saved.entries || {};
	} catch { /* cold */ }
	if (!refresh) return Object.values(cache);

	const files = allSessionFiles();
	const next = {};
	let rebuilt = 0;
	for (const file of files) {
		let st;
		try { st = fs.statSync(file); } catch { continue; }
		const prev = cache[file];
		if (prev && prev.mtimeMs === st.mtimeMs) { next[file] = prev; continue; }
		const rec = describeFile(file);
		if (rec) { next[file] = rec; rebuilt++; }
	}
	try {
		fs.writeFileSync(indexPath(), JSON.stringify({ version: INDEX_VERSION, builtAt: new Date().toISOString(), entries: next }));
	} catch { /* index is a cache; failure to persist is not fatal */ }
	return Object.values(next).map(r => ({ ...r, _rebuilt: rebuilt }));
}

/** Rank candidates: exact cwd match, then nearest path prefix, then most recent. */
export function rankCandidates(cands, fromCwd) {
	const cwd = fromCwd || process.cwd();
	const score = (c) => {
		if (!c.cwd) return 0;
		if (c.cwd === cwd) return 1_000_000;
		// Longest shared path prefix, measured in whole segments.
		const a = c.cwd.split('/'), b = cwd.split('/');
		let n = 0;
		while (n < a.length && n < b.length && a[n] === b[n]) n++;
		return n * 1000;
	};
	return [...cands].sort((x, y) => (score(y) - score(x)) || (y.mtimeMs - x.mtimeMs));
}

export class AmbiguousTarget extends Error {
	constructor(target, candidates) {
		super(`'${target}' is ambiguous — ${candidates.length} matches`);
		this.target = target;
		this.candidates = candidates;
	}
}

export class NoMatch extends Error {
	constructor(target, message) {
		super(message || `No session matches '${target}'.`);
		this.target = target;
	}
}

// --- claude.ai Remote Control links ------------------------------------------
// While Remote Control is connected, Claude Code appends `bridge-session` records
// ({sessionId, bridgeSessionId: "cse_<id>", lastSequenceNum}) to the transcript —
// often first appearing deep in the file, then repeating with a rising seq.
// User-facing links are https://claude.ai/code/session_<id> and share links
// .../cshk_<id><22 more chars>. The 24-char cut is INFERRED from observed data
// (session_/cshk_/cse_ ids agree on their first 24 base62 chars), not documented.
const LINK_ID_LEN = 24;
const LINK_RE = /^([a-z][a-z0-9+.-]*:\/\/(?:[^/?#]*\.)?claude\.ai(?:\/[^?#]*)?\/)?(session|cshk|cse)_([A-Za-z0-9]*)\/?(?:[?#].*)?$/i;
const DEFAULT_SCAN_CHUNK = 1 << 20;
let SCAN_CHUNK = DEFAULT_SCAN_CHUNK;
/** Test seam: shrink the read size so records straddle chunk boundaries. */
export function _setScanChunk(n = DEFAULT_SCAN_CHUNK) { SCAN_CHUNK = n; }

/** Does the file contain `needle` anywhere? Chunked, so huge transcripts aren't loaded. */
function fileContains(file, needle) {
	const n = Buffer.from(needle);
	const buf = Buffer.alloc(SCAN_CHUNK + n.length);
	let fd;
	try { fd = fs.openSync(file, 'r'); } catch { return false; }
	try {
		let carry = 0, pos = 0, read;
		while ((read = fs.readSync(fd, buf, carry, SCAN_CHUNK, pos)) > 0) {
			const len = carry + read;
			if (buf.subarray(0, len).indexOf(n) !== -1) return true;
			pos += read;
			carry = Math.min(n.length - 1, len);
			buf.copy(buf, 0, len - carry, len);
		}
		return false;
	} finally { fs.closeSync(fd); }
}

/**
 * Highest lastSequenceNum among this file's OWN bridge records for id24, or null.
 * Streamed in chunks: a live transcript passes V8's ~512MB string cap, and
 * readFileSync would then throw and silently turn a real match into NoMatch.
 * Splitting on the 0x0A byte is utf8-safe — it never occurs inside a multibyte
 * sequence — so each line decodes whole.
 */
function bridgeSeq(file, needle, id24) {
	const own = sessionId(file);
	const n = Buffer.from(needle);
	let best = null;
	const consider = (lineBuf) => {
		if (lineBuf.indexOf(n) === -1) return;
		let o;
		try { o = JSON.parse(lineBuf.toString('utf8')); } catch { return; }
		// sessionId must be the file's own: forks copy their parent's history,
		// bridge records included.
		if (o?.type !== 'bridge-session' || o.sessionId !== own) return;
		if (String(o.bridgeSessionId || '').slice(4, 4 + LINK_ID_LEN) !== id24) return;
		const seq = Number(o.lastSequenceNum) || 0;
		if (best === null || seq > best) best = seq;
	};
	let fd;
	try { fd = fs.openSync(file, 'r'); } catch { return null; }
	try {
		// Search for the needle, then cut out only the lines around each hit; the
		// trailing partial line carries into the next read so nothing straddles.
		const chunk = Buffer.alloc(SCAN_CHUNK);
		let rest = Buffer.alloc(0), pos = 0, read;
		while ((read = fs.readSync(fd, chunk, 0, SCAN_CHUNK, pos)) > 0) {
			pos += read;
			const data = rest.length ? Buffer.concat([rest, chunk.subarray(0, read)]) : chunk.subarray(0, read);
			let keepFrom = data.lastIndexOf(10) + 1, from = 0, idx;
			while ((idx = data.indexOf(n, from)) !== -1) {
				const ls = data.lastIndexOf(10, idx) + 1;
				const le = data.indexOf(10, idx);
				if (le === -1) { keepFrom = ls; break; }
				consider(data.subarray(ls, le));
				from = le + 1;
			}
			// Copy: `chunk` is reused by the next read.
			rest = Buffer.from(data.subarray(keepFrom));
		}
		if (rest.length) consider(rest);
	} catch { /* unreadable mid-scan: keep whatever was found */ } finally { fs.closeSync(fd); }
	return best;
}

function resolveRemoteLink(t, id) {
	if (id.length < LINK_ID_LEN) {
		// Only reached for a URL; a bare short form is left to the slug/title tiers.
		throw new NoMatch(t, `'${t}' looks like a claude.ai session link, but its id is shorter than ${LINK_ID_LEN} characters.`);
	}
	const id24 = id.slice(0, LINK_ID_LEN);
	const needle = `"bridgeSessionId":"cse_${id24}`;
	const files = [...new Set(projectDirs().flatMap(sessionFilesIn))];
	const hits = [];
	for (const file of files) {
		if (!fileContains(file, needle)) continue;
		const seq = bridgeSeq(file, needle, id24);
		if (seq === null) continue;
		let mtimeMs = 0;
		try { mtimeMs = fs.statSync(file).mtimeMs; } catch { /* raced away */ }
		hits.push({ id: sessionId(file), file, lastSequenceNum: seq, mtimeMs });
	}
	if (!hits.length) {
		throw new NoMatch(t, `No session matches '${t}'. claude.ai links resolve only for sessions whose transcript is on this machine.`);
	}
	hits.sort((a, b) => (b.lastSequenceNum - a.lastSequenceNum) || (b.mtimeMs - a.mtimeMs));
	return { file: hits[0].file, how: 'remote-link', alternates: hits.slice(1) };
}

/**
 * Resolve a target to a single transcript file.
 * Ambiguity is REJECTED, never auto-picked — same posture as `graveyard peek`.
 */
export function resolve(target, { cwd = process.cwd() } = {}) {
	if (!target) throw new NoMatch('(empty)');
	const t = String(target).trim();

	// --- Pre-tier: a claude.ai Remote Control link. Needs a content scan, but the
	// shape is unambiguous, so nothing else would match it anyway. ---
	// A bare short `session_notes` is more likely a slug/title than a truncated id,
	// so only a URL commits to the link path regardless of id length.
	const link = t.match(LINK_RE);
	if (link && (link[1] || link[3].length >= LINK_ID_LEN)) return resolveRemoteLink(t, link[3]);

	// --- Tier 0: an actual path. Bulk scanners (the weekly recap walks
	// ~/.claude/projects itself) already hold the file and should not have to
	// reverse it into a session id to be let in. Checked first because it needs no
	// directory scan and cannot be ambiguous. ---
	if (/[/\\]/.test(t) || t.endsWith('.jsonl')) {
		try {
			if (fs.statSync(t).isFile()) return { file: path.resolve(t), how: 'path' };
		} catch { /* not a path we can use — fall through to the id tiers */ }
	}

	// --- Tier 1: id / id-prefix. Directory scan only, no file reads. ---
	const files = allSessionFiles();
	const exact = files.filter(f => sessionId(f).toLowerCase() === t.toLowerCase());
	if (exact.length === 1) return { file: exact[0], how: 'id' };
	if (exact.length > 1) throw new AmbiguousTarget(t, rankCandidates(exact.map(describeFile).filter(Boolean), cwd));

	// 2 chars is enough to treat it as an id prefix: listing candidates is far more
	// useful than a bare "not found" when someone types the first few characters.
	const looksLikeId = /^[0-9a-f]{2,}(-[0-9a-f]+)*$/i.test(t);
	if (looksLikeId) {
		const pre = files.filter(f => sessionId(f).toLowerCase().startsWith(t.toLowerCase()));
		if (pre.length === 1) return { file: pre[0], how: 'id-prefix' };
		if (pre.length > 1) {
			throw new AmbiguousTarget(t, rankCandidates(pre.map(describeFile).filter(Boolean), cwd));
		}
	}

	// --- Tier 2: slug / title. Needs the index. ---
	const idx = loadIndex();
	const needle = t.toLowerCase();
	let hits = idx.filter(r => (r.slug || '').toLowerCase() === needle);
	if (!hits.length) hits = idx.filter(r => (r.title || '').toLowerCase() === needle);
	if (!hits.length) {
		hits = idx.filter(r =>
			(r.slug || '').toLowerCase().includes(needle) ||
			(r.title || '').toLowerCase().includes(needle));
	}

	if (!hits.length) throw new NoMatch(t);
	const ranked = rankCandidates(hits, cwd);
	// An exact cwd match is a decisive win; anything else ambiguous gets listed.
	if (ranked.length === 1 || (ranked[0].cwd === cwd && ranked[1].cwd !== cwd)) {
		return { file: ranked[0].file, how: 'name' };
	}
	throw new AmbiguousTarget(t, ranked);
}
