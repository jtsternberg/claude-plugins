// =============================================================================
// jsonl.mjs — read a JSONL file one line at a time, from either end.
//
// A live transcript passes V8's ~512 MB string cap, so no reader here holds more
// than one line (plus one chunk) at once. Splitting on the 0x0A byte is utf8-safe:
// it never occurs inside a multibyte sequence, so each line decodes whole.
// =============================================================================

import fs from 'node:fs';

const CHUNK_BYTES = 1 << 20;

function decode(pieces) {
	// A single line past the string cap is unreadable, the same as a malformed one.
	try { return (pieces.length === 1 ? pieces[0] : Buffer.concat(pieces)).toString('utf8'); } catch { return ''; }
}

/** Up to `len` bytes at `pos`; readSync may return short, and a file can shrink mid-read. */
function readAt(fd, pos, len) {
	const buf = Buffer.allocUnsafe(len);
	let got = 0, n;
	while (got < len && (n = fs.readSync(fd, buf, got, len - got, pos + got)) > 0) got += n;
	return buf.subarray(0, got);
}

/**
 * Lines from the last to the first, as { text, start, size }: `start` is the line's
 * byte offset, `size` the file size when the read began (a live file keeps growing).
 * Breaking out of the loop stops the reading and closes the file.
 */
export function* linesBackward(file, { chunkBytes = CHUNK_BYTES } = {}) {
	const fd = fs.openSync(file, 'r');
	try {
		const size = fs.fstatSync(fd).size;
		let pos = size;
		let pieces = [];           // the line being assembled, in file order
		while (pos > 0) {
			const len = Math.min(chunkBytes, pos);
			pos -= len;
			const buf = readAt(fd, pos, len);
			let end = buf.length;
			while (end > 0) {
				const nl = buf.lastIndexOf(10, end - 1);
				if (nl === -1) break;
				yield { text: decode([buf.subarray(nl + 1, end), ...pieces]), start: pos + nl + 1, size };
				pieces = [];
				end = nl;
			}
			if (end > 0) pieces.unshift(buf.subarray(0, end));
		}
		if (pieces.length) yield { text: decode(pieces), start: 0, size };
	} finally { fs.closeSync(fd); }
}

/** Lines from the first onward, as { text, end }. `end` is the offset just past the line. */
export function* linesForward(file, { chunkBytes = CHUNK_BYTES } = {}) {
	const fd = fs.openSync(file, 'r');
	try {
		let pos = 0, pieces = [], buf;
		while ((buf = readAt(fd, pos, chunkBytes)).length) {
			let from = 0, nl;
			while ((nl = buf.indexOf(10, from)) !== -1) {
				yield { text: decode([...pieces, buf.subarray(from, nl)]), end: pos + nl + 1 };
				pieces = [];
				from = nl + 1;
			}
			if (from < buf.length) pieces.push(buf.subarray(from));
			pos += buf.length;
		}
		if (pieces.length) yield { text: decode(pieces), end: pos };
	} finally { fs.closeSync(fd); }
}
