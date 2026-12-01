// Load the "require" function:
importScripts("require.js");
// make the "require" function available to all
Tarp.require({expose: true});
// Have a global variable:
var global = self;
var sharedArray;
let commandGeneration;
const decoder = new TextDecoder();
// and a Buffer variable
var Buffer = require('buffer').Buffer;
var process = require('process');

// Functions to deal with WebAssembly:
// These should load a wasm program: http://andrewsweeney.net/post/llvm-to-wasm/
/* Array of bytes to base64 string decoding */
// Modules for @wasmer:
const { WASI, WASIError, WASIExitError } = require('@wasmer/wasi/lib');
const { WASI_FILETYPE_DIRECTORY, WASI_FILETYPE_SOCKET_STREAM, WASI_RIGHT_FD_READ, WASI_RIGHT_FD_WRITE,
	WASI_RIGHT_FD_SEEK, WASI_RIGHT_FD_TELL, WASI_WHENCE_CUR } = require('@wasmer/wasi/lib/constants');
const browserBindings = require('@wasmer/wasi/lib/bindings/browser').default;
const WasmFs = require('@wasmer/wasmfs').WasmFs;
// Experiment: don't call lowerI64Imports, see if that works.
// const lowerI64Imports = require("@wasmer/wasm-transformer").lowerI64Imports

function b64ToUint6 (nChr) {

	return nChr > 64 && nChr < 91 ?
		nChr - 65
		: nChr > 96 && nChr < 123 ?
		nChr - 71
		: nChr > 47 && nChr < 58 ?
		nChr + 4
		: nChr === 43 ?
		62
		: nChr === 47 ?
		63
		:
		0;

}

function base64DecToArr (sBase64, nBlockSize) {
	var
	sB64Enc = sBase64.replace(/[^A-Za-z0-9\+\/]/g, ""), nInLen = sB64Enc.length,
		nOutLen = nBlockSize ? Math.ceil((nInLen * 3 + 1 >>> 2) / nBlockSize) * nBlockSize : nInLen * 3 + 1 >>> 2, aBytes = new Uint8Array(nOutLen);

	for (var nMod3, nMod4, nUint24 = 0, nOutIdx = 0, nInIdx = 0; nInIdx < nInLen; nInIdx++) {
		nMod4 = nInIdx & 3;
		nUint24 |= b64ToUint6(sB64Enc.charCodeAt(nInIdx)) << 18 - 6 * nMod4;
		if (nMod4 === 3 || nInLen - nInIdx === 1) {
			for (nMod3 = 0; nMod3 < 3 && nOutIdx < nOutLen; nMod3++, nOutIdx++) {
				aBytes[nOutIdx] = nUint24 >>> (16 >>> nMod3 & 24) & 255;
			}
			nUint24 = 0;
		}
	}
	return aBytes;
}

function bytesToBase64(bytes) {
  const binString = Array.from(bytes, (byte) =>
    String.fromCodePoint(byte),
  ).join("");
  return btoa(binString);
}


function interactiveKeyboardInput(inputLength) {
	// Send a request to the outside:
	Atomics.store(sharedArray, 0, 0);
	sharedArray[0] = 0;
	postMessage(["keyboard", inputLength]);
	// Freeze ourselves until the response is ready:
	Atomics.wait(sharedArray, 0, 0);
	result = '';
	// Decode the response (by slices of 2047 bytes):
	let length = sharedArray[0] - 1;
	while (length >= 0) {
		let bytes = new Int8Array(length);
		for (let i = 0; i < length; i++) {
			result += String.fromCharCode(sharedArray[i+1]);
		}
		if (length == 2047) {
			// wait for the next chunk:
			// Need to tell it to send the next chunk!
			Atomics.store(sharedArray, 0, 0);
			sharedArray[0] = 0;
			postMessage(["sendNextChunk"]);
			Atomics.wait(sharedArray, 0, 0, 10000);
			length = sharedArray[0] - 1;
		} else {
			break;
		}
	}
	// Need to base64-encode in case there are emojis or other utf-8 characters:
	return bytesToBase64(new TextEncoder().encode(result));
}

function prompt(string) {
	// Send a request to the outside:
	sharedArray[0] = 0;
	Atomics.store(sharedArray, 0, 0);
	postMessage(["prompt", string, commandGeneration]);
	// Freeze ourselves until the response is ready:
	Atomics.wait(sharedArray, 0, 0, 500);
	result = '';
	// Decode the response (by slices of 8192 bytes):
	let length = sharedArray[0] - 1;
	while (length >= 0) {
		let bytes = new Int8Array(length);
		for (let i = 0, j=1; i < length; i+=4, j++) {
			bytes[i  ] = sharedArray[j] & 0xFF;
			bytes[i+1] = (sharedArray[j] >>  8) & 0xFF;
			bytes[i+2] = (sharedArray[j] >> 16) & 0xFF;
			bytes[i+3] = (sharedArray[j] >> 24) & 0xFF;
		}
		result += decoder.decode(bytes);
		if (length == 8192) {
			// wait for the next chunk:
			// Need to tell it to send the next chunk!
			sharedArray[0] = 0;
			Atomics.store(sharedArray, 0, 0);
			postMessage(["sendNextChunk"]);
			let reason = Atomics.wait(sharedArray, 0, 0, 10000);
			length = sharedArray[0] - 1;
		} else {
			break;
		}
	}
	return result;
}

// ashell_v1 process imports use the Preview 1 errno numbering.
function processImports(wasi, memory, environment, generation, prelude, closeOnExec, ownedPreopens, registeredSpawn, stageExec) {
	const errno = { badFD: 8, tooBig: 1, fault: 21, encoding: 25, invalid: 28, io: 29, tooManyFDs: 33,
		noExec: 45, notSupported: 58, notTTY: 59, overflow: 61 };
	const ioLimit = 4096;
	const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
	const encoder = new TextEncoder();
	const maxRequestBytes = 256 * 1024;
	const maxVector = 4096;
	const response = new SharedArrayBuffer(8196);
	const responseLength = new Int32Array(response, 0, 1);
	const streams = prelude?.streams ?? new Map([0, 1, 2].map(fd => [wasi.FD_MAP.get(fd), fd]));

	function exchange(message) {
		const json = JSON.stringify({ ...message, generation });
		if (json.length > maxRequestBytes || encoder.encode(json).length > maxRequestBytes) return `-${errno.tooBig} 0`;
		// A late legacy I/O reply must not release a pending process request.
		Atomics.store(responseLength, 0, 0);
		postMessage(['processPrompt', 'ashell-process\n' + json, response]);
		Atomics.wait(responseLength, 0, 0);
		const length = Atomics.load(responseLength, 0) - 1;
		// TextDecoder does not accept shared-buffer views in every browser.
		return decoder.decode(new Uint8Array(response, 4, length).slice());
	}

	function request(message) {
		const match = /^(-?\d+) (\d+)(?: ([A-Za-z0-9+/=]+))?$/.exec(exchange(message));
		if (!match) return [-errno.io, 0];
		return [Number(match[1]), Number(match[2]), match[3]];
	}

	function openPair(op) {
		const reply = exchange({ op });
		const failure = /^(-\d+) 0$/.exec(reply);
		if (failure) throw Number(failure[1]);
		const pair = /^0 (\d+) (\d+)$/.exec(reply);
		const valid = part => /^\d+$/.test(part) && Number(part) >= 3 && Number(part) <= 0x7fffffff;
		if (pair && valid(pair[1]) && valid(pair[2]) && Number(pair[1]) !== Number(pair[2])) {
			return pair.slice(1).map(Number);
		}
		// Do not publish a partial pair; release recoverable host handles.
		if (reply.startsWith('0 ')) {
			for (const fd of new Set(reply.split(' ').slice(1, 3).filter(valid).map(Number))) request({ op: 'close', fd });
		}
		throw -errno.io;
	}

	if (!prelude && ownedPreopens) {
		for (const fd of [0, 1, 2]) {
			const [status, duplex] = request({ op: 'terminal-stdio', fd });
			if (status === 0 && duplex === 1) {
				const entry = wasi.FD_MAP.get(fd);
				entry.rights.base |= WASI_RIGHT_FD_READ | WASI_RIGHT_FD_WRITE;
				entry.commandTerminal = true;
			}
		}
	}

	const cwdSelector = 0x7fffffff;
	let registeredCwd, cwdEntry;
	if ((ownedPreopens || registeredSpawn) && !prelude) {
		let pair;
		try { pair = openPair('preopens'); }
		catch (error) { throw new WASIError(Number.isInteger(error) ? -error : errno.io); }
		if (registeredSpawn) {
			const [status, handle] = request({ op: 'dup', fd: pair[0] });
			if (status !== 0 || handle < 3 || handle > 0x7fffffff) throw new WASIError(status < 0 ? -status : errno.io);
			registeredCwd = handle; // Owned by the host generation, not a guest FD slot.
		}
		for (const [index, handle] of pair.entries()) {
			Object.assign(wasi.FD_MAP.get(index + 3), { real: handle, descriptorBacked: true });
		}
		if (registeredCwd !== undefined) {
			cwdEntry = { ...wasi.FD_MAP.get(3), fakePath: undefined };
			// Only these synchronous path queries can resolve the private cwd.
			// Do not expose it to the ordinary FD table, close/dup or snapshots.
			for (const name of ['path_open', 'path_filestat_get', 'fd_fdstat_get']) {
				const original = wasi.wasiImport[name];
				wasi.wasiImport[name] = (fd, ...args) => {
					if (fd !== cwdSelector) return original(fd, ...args);
					wasi.FD_MAP.set(fd, { ...cwdEntry, real: registeredCwd });
					try { return original(fd, ...args); }
					finally { wasi.FD_MAP.delete(fd); }
				};
			}
		}
		wasi.pathCapabilities = {
			openAt(fd, path, flags) {
				const [status, handle] = request({ op: 'open-at', fd, path, flags });
				if (status < 0) throw new WASIError(-status);
				if (status !== 0 || handle < 3 || handle > 0x7fffffff) throw new WASIError(errno.io);
				return handle;
			},
			statAt(fd, path, follow) {
				const [status, , encoded] = request({ op: 'stat-at', fd, path, follow });
				if (status < 0) throw new WASIError(-status);
				if (status !== 0 || !encoded) throw new WASIError(errno.io);
				return decoder.decode(base64DecToArr(encoded));
			},
		};
	}

	function decode(view, pointer, length) {
		pointer >>>= 0;
		length >>>= 0;
		if (pointer + length > view.byteLength) throw -errno.fault;
		if (length > maxRequestBytes) throw -errno.tooBig;
		let string;
		try {
			string = utf8.decode(new Uint8Array(view.buffer, pointer, length));
		} catch (_) {
			throw -errno.encoding;
		}
		if (string.includes('\0')) throw -errno.invalid;
		return string;
	}

	function vector(view, pointer, count) {
		pointer >>>= 0;
		count >>>= 0;
		if (count > maxVector) throw -errno.tooBig;
		if (pointer + count * 8 > view.byteLength) throw -errno.fault;
		const strings = [];
		let bytes = 0;
		for (let i = 0; i < count; i++, pointer += 8) {
			const length = view.getUint32(pointer + 4, true);
			bytes += length;
			if (bytes > maxRequestBytes) throw -errno.tooBig;
			strings.push(decode(view, view.getUint32(pointer, true), length));
		}
		return strings;
	}

	function viewAt(output, length = 4) {
		const buffer = memory()?.buffer;
		if (!buffer || (output >>> 0) + length > buffer.byteLength) throw -errno.fault;
		return new DataView(buffer);
	}

	function install(fd, handle, write) {
		wasi.FD_MAP.set(fd, {
			processHandle: handle,
			// Opaque handles must never reach Wasmer's legacy raw-descriptor prompts.
			real: -1,
			filetype: WASI_FILETYPE_SOCKET_STREAM,
			rights: { base: write ? WASI_RIGHT_FD_WRITE : WASI_RIGHT_FD_READ, inheriting: BigInt(0) },
		});
	}

	function nextFD(excluding, minimum = 0) {
		for (let fd = minimum; fd <= 0x7fffffff; fd++) {
			if (fd !== excluding && !wasi.FD_MAP.has(fd)) return fd;
		}
		throw -errno.tooManyFDs;
	}

	function processEntry(fd) {
		const entry = wasi.FD_MAP.get(fd >>> 0);
		return entry?.processHandle === undefined ? undefined : entry;
	}

	function nativeHandle(entry) {
		return entry?.processHandle ?? (entry?.descriptorBacked ? entry.real : undefined);
	}

	function childStreams(view, actions, count) {
		count >>>= 0;
		actions >>>= 0;
		if (count > maxVector) throw -errno.tooBig;
		if (actions + count * 12 > view.byteLength) throw -errno.fault;
		const fds = new Map(wasi.FD_MAP);
		for (let i = 0; i < count; i++, actions += 12) {
			const op = view.getInt32(actions, true);
			const source = view.getInt32(actions + 4, true);
			const target = view.getInt32(actions + 8, true);
			if (!fds.has(source)) throw -errno.badFD;
			if (op === 1) {
				if (target < 0 || target > 2) throw -errno.notSupported;
				fds.set(target, fds.get(source));
			} else if (op === 2) {
				fds.delete(source);
			} else {
				throw -errno.invalid;
			}
		}
		return [0, 1, 2].map(fd => {
			const entry = fds.get(fd);
			if (!entry) throw -errno.badFD;
			const handle = nativeHandle(entry);
			if (handle !== undefined) return handle;
			const stream = streams.get(entry);
			if (stream === undefined) throw -errno.notSupported;
			return stream;
		});
	}

	function childCapabilities(view, actions, count, fork = false) {
		count >>>= 0;
		actions >>>= 0;
		if (count > 256) throw -errno.tooBig;
		if (actions + count * 12 > view.byteLength) throw -errno.fault;
		const fds = new Map(wasi.FD_MAP);
		const closedOnExec = new Set(closeOnExec);
		const noPreopen = new Set();
		for (let i = 0; i < count; i++, actions += 12) {
			const op = view.getInt32(actions, true);
			const source = view.getInt32(actions + 4, true);
			const target = view.getInt32(actions + 8, true);
			if (!fds.has(source)) throw -errno.badFD;
			if (op === 1) {
				if (target < 0 || target === 0x7fffffff) throw -errno.badFD;
				fds.set(target, fds.get(source));
				closedOnExec.delete(target);
				if (source !== target) noPreopen.add(target);
			} else if (op === 2) {
				fds.delete(source);
			} else {
				throw -errno.invalid;
			}
		}
		const slots = [];
		for (const [slot, entry] of fds) {
			if (!fork && closedOnExec.has(slot)) continue;
			if (slots.length === 256) throw -errno.tooBig;
			const handle = nativeHandle(entry) ?? streams.get(entry);
			if (handle === undefined) throw -errno.notSupported;
			const directory = entry.filetype === WASI_FILETYPE_DIRECTORY;
			const access = directory ? 0 : (
				((entry.rights.base & WASI_RIGHT_FD_READ) !== 0n ? 0x100 : 0) |
				((entry.rights.base & WASI_RIGHT_FD_WRITE) !== 0n ? 0x200 : 0));
			if (!directory && access === 0) throw -errno.notSupported;
			slots.push({ slot, handle, directory, access, cloexec: fork && closedOnExec.has(slot),
				label: noPreopen.has(slot) ? undefined : entry.fakePath });
		}
		return slots.sort((a, b) => a.slot - b.slot);
	}

	// wasi-libc stops scanning preopens on EBADF. A pipe is never a preopen.
	for (const name of ['fd_prestat_get', 'fd_prestat_dir_name']) {
		const original = wasi.wasiImport[name];
		wasi.wasiImport[name] = (fd, ...args) => processEntry(fd) ? errno.badFD : original(fd, ...args);
	}

	const originalClose = wasi.wasiImport.fd_close;
	wasi.wasiImport.fd_close = fd => {
		const handle = nativeHandle(wasi.FD_MAP.get(fd >>> 0));
		if (handle === undefined) {
			const result = originalClose(fd);
			if (!wasi.FD_MAP.has(fd >>> 0)) closeOnExec.delete(fd >>> 0);
			return result;
		}
		const [status] = request({ op: 'close', fd: handle });
		// The host consumes the owned handle, even if close reports an error.
		wasi.FD_MAP.delete(fd >>> 0);
		closeOnExec.delete(fd >>> 0);
		return -status;
	};

	function closeForReplacement(fd) {
		// Only legacy path-only preopens have no handle to close.
		const entry = wasi.FD_MAP.get(fd);
		if (entry?.fakePath !== undefined && !entry.descriptorBacked) {
			wasi.FD_MAP.delete(fd);
			closeOnExec.delete(fd);
			return 0;
		}
		return wasi.wasiImport.fd_close(fd);
	}

	const originalRenumber = wasi.wasiImport.fd_renumber;
	wasi.wasiImport.fd_renumber = (from, to) => {
		const source = wasi.FD_MAP.get(from >>> 0);
		if (!source || !wasi.FD_MAP.has(to >>> 0)) return errno.badFD;
		if (from === to) return 0;
		let status;
		if (nativeHandle(source) === undefined && nativeHandle(wasi.FD_MAP.get(to >>> 0)) === undefined) {
			status = originalRenumber(from, to);
		} else {
			status = closeForReplacement(to >>> 0);
			if (status === 0) {
				wasi.FD_MAP.delete(from >>> 0);
				wasi.FD_MAP.set(to >>> 0, source);
			}
		}
		if (status === 0) {
			if (closeOnExec.delete(from >>> 0)) closeOnExec.add(to >>> 0);
			else closeOnExec.delete(to >>> 0);
		}
		return status;
	};

	function processIO(entry, fd, write, iovs, count, transferred, position) {
		let rights = write ? WASI_RIGHT_FD_WRITE : WASI_RIGHT_FD_READ;
		let offset;
		if (position !== undefined) {
			rights |= WASI_RIGHT_FD_SEEK;
			if (BigInt.asUintN(64, position) > 0x7fffffffffffffffn) return errno.overflow;
			offset = String(position);
		}
		if ((entry.rights.base & rights) !== rights) return errno.badFD;
		try {
			const view = viewAt(transferred);
			iovs >>>= 0;
			count >>>= 0;
			if (iovs + count * 8 > view.byteLength) return errno.fault;
			for (let i = 0; i < count; i++) {
				const offset = iovs + i * 8;
				if (view.getUint32(offset, true) + view.getUint32(offset + 4, true) > view.byteLength) return errno.fault;
			}
			for (let i = 0; i < count; i++) {
				const iov = iovs + i * 8;
				const length = Math.min(view.getUint32(iov + 4, true), ioLimit);
				if (length === 0) continue;
				const buffer = new Uint8Array(view.buffer, view.getUint32(iov, true), length);
				const [status, moved, data] = request(write
					? { op: 'write', fd, offset, data: bytesToBase64(buffer) }
					: { op: 'read', fd, offset, length });
				if (status !== 0) return -status;
				if (moved > length) return errno.io;
				if (!write && moved !== 0) {
					const bytes = base64DecToArr(data ?? '');
					if (bytes.length !== moved) return errno.io;
					buffer.set(bytes);
				}
				// Pipe I/O may return a short transfer, including the first nonempty iovec.
				view.setUint32(transferred >>> 0, moved, true);
				return 0;
			}
			view.setUint32(transferred >>> 0, 0, true);
			return 0;
		} catch (_) {
			return errno.fault;
		}
	}

	for (const [name, write, positioned] of [
		['fd_read', false, false], ['fd_write', true, false], ['fd_pread', false, true], ['fd_pwrite', true, true],
	]) {
		const original = wasi.wasiImport[name];
		wasi.wasiImport[name] = (fd, iovs, count, ...args) => {
			const entry = wasi.FD_MAP.get(fd >>> 0);
			const handle = nativeHandle(entry) ?? (entry?.commandTerminal ? streams.get(entry) : undefined);
			if (handle === undefined) return original(fd, iovs, count, ...args);
			return positioned ? processIO(entry, handle, write, iovs, count, args[1], args[0])
			                  : processIO(entry, handle, write, iovs, count, args[0]);
		};
	}

	for (const [name, tell] of [['fd_seek', false], ['fd_tell', true]]) {
		const original = wasi.wasiImport[name];
		wasi.wasiImport[name] = (fd, ...args) => {
			const entry = wasi.FD_MAP.get(fd >>> 0);
			const handle = nativeHandle(entry);
			if (handle === undefined) return original(fd, ...args);
			const right = tell ? WASI_RIGHT_FD_TELL : WASI_RIGHT_FD_SEEK;
			if ((entry.rights.base & right) === 0n) return errno.badFD;
			try {
				const [offset, whence, output] = tell ? [0n, WASI_WHENCE_CUR, args[0]] : args;
				const view = viewAt(output, 8);
				const reply = exchange({ op: 'seek', fd: handle, offset: String(offset), whence });
				const match = /^(-?\d+) (\d+)$/.exec(reply);
				if (!match) return errno.io;
				if (match[1] !== '0') return -Number(match[1]);
				const position = BigInt(match[2]);
				if (position > 0x7fffffffffffffffn) return errno.io;
				view.setBigUint64(output >>> 0, position, true);
				return 0;
			} catch (_) {
				return errno.fault;
			}
		};
	}

	const imports = {
		forkIndexed(image, checkpoint, argv) {
			if (registeredCwd === undefined) return -errno.notSupported;
			const opened = [];
			try {
				const slots = childCapabilities(new DataView(checkpoint.buffer), 0, 0, true);
				for (const bytes of [image, checkpoint]) {
					const [status, fd] = request({ op: 'fork-file' });
					if (status !== 0) return status;
					if (fd < 3 || fd > 0x7fffffff) return -errno.io;
					opened.push(fd);
					for (let offset = 0; offset < bytes.length;) {
						const data = bytes.subarray(offset, offset + ioLimit);
						const [error, moved] = request({ op: 'write', fd, offset: String(offset), data: bytesToBase64(data) });
						if (error !== 0) return error;
						if (moved < 1 || moved > data.length) return -errno.io;
						offset += moved;
					}
				}
				const [status, pid] = request({ op: 'fork', directory: opened[0], fd: opened[1], cwd: registeredCwd,
					argv, env: environment(), slots });
				return status !== 0 ? status : pid >= 128 && pid <= 0x7fffffff ? pid : -errno.io;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			} finally {
				for (const fd of opened) request({ op: 'close', fd });
			}
		},
		process_pipe(pair) {
			if (prelude) return -errno.notSupported;
			try {
				if (!pair) return -errno.fault;
				const output = viewAt(pair, 8);
				const read = nextFD();
				const write = nextFD(read);
				const [readHandle, writeHandle] = openPair('pipe');
				install(read, readHandle, false);
				install(write, writeHandle, true);
				output.setInt32(pair >>> 0, read, true);
				output.setInt32((pair >>> 0) + 4, write, true);
				return 0;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_fd_flags(fd, value) {
			if (fd < 0 || !wasi.FD_MAP.has(fd)) return -errno.badFD;
			if (value === -1) return closeOnExec.has(fd) ? 1 : 0;
			if (value === 1) closeOnExec.add(fd);
			else if (value === 0) closeOnExec.delete(fd);
			else return -errno.invalid;
			return 0;
		},
		process_dup(source, minimum) {
			if (prelude) return -errno.notSupported;
			if (source < 0 || !wasi.FD_MAP.has(source)) return -errno.badFD;
			if (minimum < 0 || minimum >= cwdSelector) return -errno.invalid;
			try {
				const target = nextFD(cwdSelector, minimum);
				const status = imports.process_dup2(source, target);
				return status === 0 ? target : status;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_dup2(source, target) {
			if (source < 0 || target < 0 || (registeredSpawn && target === cwdSelector) || !wasi.FD_MAP.has(source)) return -errno.badFD;
			if (source === target) return 0;
			if (prelude) {
				// A private fd map borrows the parent's entries. No physical dup or
				// close occurs until spawn resolves final stdio against those entries.
				wasi.FD_MAP.set(target, wasi.FD_MAP.get(source));
				closeOnExec.delete(target);
				return 0;
			}
			const entry = wasi.FD_MAP.get(source);
			const sourceHandle = nativeHandle(entry) ?? streams.get(entry);
			if (sourceHandle === undefined) return -errno.notSupported;
			const [status, handle] = request({ op: 'dup', fd: sourceHandle });
			if (status !== 0) return status;
			if (!handle) return -errno.io;
			if (wasi.FD_MAP.has(target)) {
				const error = closeForReplacement(target);
				if (error !== 0) {
					request({ op: 'close', fd: handle });
					return -error;
				}
			}
			const aliased = entry.descriptorBacked ? { real: handle } : { processHandle: handle };
			wasi.FD_MAP.set(target, { ...entry, ...aliased, rights: { ...entry.rights } });
			closeOnExec.delete(target);
			return 0;
		},
		process_has_cwd() { return registeredCwd === undefined ? 0 : 1; },
		process_chdir_at(directory, path, pathLength) {
			if (prelude || registeredCwd === undefined) return -errno.notSupported;
			try {
				const source = directory === cwdSelector ? registeredCwd : nativeHandle(wasi.FD_MAP.get(directory));
				if (source === undefined) return -errno.badFD;
				const relative = decode(viewAt(path, pathLength >>> 0), path, pathLength);
				const [status, handle] = request({ op: 'open-cwd-at', fd: source, path: relative });
				if (status !== 0) return status;
				if (handle < 3 || handle > 0x7fffffff) return -errno.io;
				const old = registeredCwd;
				registeredCwd = handle;
				request({ op: 'close', fd: old });
				return 0;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_spawn_at(directory, path, pathLength, argv, argc, envp, envc, actions, actionCount, child) {
			if (prelude || registeredCwd === undefined) return -errno.notSupported;
			try {
				if (!child) return -errno.fault;
				const view = viewAt(child);
				const source = directory === cwdSelector ? registeredCwd : nativeHandle(wasi.FD_MAP.get(directory));
				if (source === undefined) return -errno.badFD;
				const [result, pid] = request({
					op: 'spawn-at', directory: source, cwd: registeredCwd,
					path: decode(view, path, pathLength), argv: vector(view, argv, argc), env: vector(view, envp, envc),
					slots: childCapabilities(view, actions, actionCount),
				});
				if (result === 0) {
					if (pid < 128 || pid > 0x7fffffff) return -errno.io;
					view.setInt32(child >>> 0, pid, true);
				}
				return result;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_spawn(path, pathLength, argv, argc, envp, envc, actions, actionCount, flags, child) {
			try {
				if (!prelude && flags & 4) {
					if ((flags !== 4 && flags !== 5) || actionCount !== 0 || registeredCwd === undefined) return -errno.notSupported;
					const view = viewAt(path, pathLength >>> 0);
					const slots = childCapabilities(view, 0, 0).filter(entry => entry.slot < 3);
					const [result, status] = request({ op: 'exec-native', cwd: registeredCwd,
						path: decode(view, path, pathLength), argv: vector(view, argv, argc), env: vector(view, envp, envc), slots });
					if (result !== 0) return result;
					// The broker already moved this logical process. Never return to the old image.
					throw new WASIExitError(status);
				}
				if (Boolean(prelude) !== Boolean(flags & 4)) return -errno.notSupported;
				if (flags & ~7 || argc === 0 || ((flags & 2) && envc !== 0)) return -errno.invalid;
				const view = viewAt(child);
				const [result, pid] = request({
					op: 'spawn',
					path: decode(view, path, pathLength),
					argv: vector(view, argv, argc),
					env: flags & 2 ? environment() : vector(view, envp, envc),
					searchPath: Boolean(flags & 1),
					streams: childStreams(view, actions, actionCount),
				});
				if (result === 0) {
					if (prelude) {
						prelude.admitted = pid;
						throw prelude;
					}
					view.setInt32(child >>> 0, pid, true);
				} else if (prelude) {
					prelude.execError = result;
				}
				return result;
			} catch (error) {
				if ((prelude && error === prelude) || error instanceof WASIExitError) throw error;
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_exec_at(directory, path, pathLength, argv, argc, envp, envc) {
			if (prelude || registeredCwd === undefined) return -errno.notSupported;
			let commit;
			try {
				const source = directory === cwdSelector ? registeredCwd : nativeHandle(wasi.FD_MAP.get(directory));
				if (source === undefined) return -errno.badFD;
				const view = viewAt(path, pathLength >>> 0);
				const args = vector(view, argv, argc), env = vector(view, envp, envc);
				if (!args.length || env.some(entry => entry.indexOf('=') <= 0)) return -errno.invalid;
				// O_NONBLOCK makes even a FIFO lookup return; type, permissions
				// and bytes are checked on this same held file description.
				const [status, handle] = request({ op: 'open-at', fd: source, flags: 4,
					path: decode(view, path, pathLength) });
				if (status !== 0) return status;
				if (handle < 3 || handle > 0x7fffffff) return -errno.io;
				try {
					const info = prompt('libc\nfstat\n' + handle);
					const mode = /\bst_mode: (\d+)/.exec(info);
					const length = /\bst_size: (\d+)/.exec(info);
					if (!mode || !length) return -errno.io;
					if ((Number(mode[1]) & 0xf000) !== 0x8000 || (Number(mode[1]) & 0o111) === 0) return -2;
					const size = Number(length[1]);
					if (size < 8) return -errno.noExec;
					if (size > 32 * 1024 * 1024) return -errno.tooBig;
					const bytes = new Uint8Array(size);
					for (let offset = 0; offset < size;) {
						const length = Math.min(ioLimit, size - offset);
						const [error, moved, data] = request({ op: 'read', fd: handle, offset: String(offset), length });
						if (error !== 0) return error;
						if (moved === 0 || moved > length) return -errno.noExec;
						const chunk = base64DecToArr(data ?? '');
						if (chunk.length !== moved) return -errno.io;
						bytes.set(chunk, offset);
						offset += moved;
					}
					commit = stageExec(bytes, args, env);
				} finally {
					request({ op: 'close', fd: handle });
				}
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
			// Image construction is complete. No failure may return to the old
			// instance after the first CLOEXEC slot is consumed.
			for (const fd of closeOnExec) closeForReplacement(fd);
			commit();
		},
		process_identity(output) {
			if (prelude) return -errno.notSupported;
			try {
				const offset = output >>> 0;
				if (!offset) return -errno.fault;
				const view = viewAt(offset, 16);
				const [status, , encoded] = request({ op: 'identity' });
				if (status !== 0) return status;
				const binary = atob(encoded);
				if (binary.length !== 16) return -errno.io;
				for (let i = 0; i < binary.length; i++) view.setUint8(offset + i, binary.charCodeAt(i));
				return 0;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_tty(operation, fd, value, pointer) {
			if (prelude) return -errno.notSupported;
			if (operation < 0 || operation > 3) return -errno.invalid;
			const entry = wasi.FD_MAP.get(fd >>> 0);
			if (!entry) return -errno.badFD;
			const handle = nativeHandle(entry) ?? streams.get(entry);
			if (handle === undefined) return -errno.notTTY;
			try {
				let bytes, data;
				if (operation < 2) {
					if (pointer === 0) return -errno.fault;
					const view = viewAt(pointer, 44);
					bytes = new Uint8Array(view.buffer, pointer >>> 0, 44);
					if (operation === 1) data = btoa(String.fromCharCode(...bytes));
				}
				const [status, result, encoded] = request({ op: 'tty', fd: handle, flags: operation, signal: value, data });
				if (status !== 0) return status;
				if (operation === 0) {
					const output = atob(encoded);
					if (output.length !== bytes.length) return -errno.io;
					for (let i = 0; i < bytes.length; i++) bytes[i] = output.charCodeAt(i);
				}
				return result;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_control(operation, target, value) {
			if (prelude) return -errno.notSupported;
			try {
				const [result, output] = request({ op: 'control', flags: operation, child: target, signal: value });
				return result === 0 ? output : result;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_kill(child, signal) {
			if (prelude) return -errno.notSupported;
			try {
				const [result] = request({ op: 'kill', child, signal });
				return result;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_wait(child, flags, status) {
			if (prelude) return -errno.notSupported;
			try {
				if (flags === 2) return request({ op: 'peek', child })[0];
				if (flags & ~13) return -errno.invalid;
				const view = viewAt(status);
				// Do not block the UI actor while the worker is running.
				for (;;) {
					const [result, encoded] = request({ op: 'wait', child, flags: flags & 12 });
					if (result > 0) view.setInt32(status >>> 0, encoded, true);
					if (result !== 0 || flags & 1) return result;
					Atomics.wait(sharedArray, 0, Atomics.load(sharedArray, 0), 20);
				}
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
	};
	return imports;
}

// The module is already compiled. Read only the vector sizes of the two
// segment sections; the registered receiver checks the no-passive profile.
function indexedSegmentCounts(bytes) {
	let pos = 8;
	const count = end => {
		let result = 0;
		for (let shift = 0; shift <= 28 && pos < end; shift += 7) {
			const byte = bytes[pos++];
			if (shift === 28 && byte > 15) break;
			result += (byte & 127) * 2 ** shift;
			if (!(byte & 128)) return result;
		}
		throw new Error('Invalid indexed fork section size');
	};
	let data = 0, elements = 0, hasStart = false;
	while (pos < bytes.length) {
		const section = bytes[pos++];
		const length = count(bytes.length), end = pos + length;
		if (end > bytes.length) throw new Error('Truncated indexed fork image');
		if (section === 8) hasStart = true;
		if (section === 9) elements = count(end);
		if (section === 11) data = count(end);
		pos = end;
	}
	return { data, elements, hasStart };
}

// ASJ1 frame + ASFK v1 store, matching the registered receiver. Functions
// cross realms only as indices into the exact image, never as references.
function indexedForkCheckpoint(exports, saved, indexed) {
	const prefix = '__ashell_fork_v1_', budget = 65536;
	const keys = Object.keys(exports);
	const names = tag => keys.filter(key => key.startsWith(prefix + tag) && /^\d+$/.test(key.slice(prefix.length + 1)))
		.sort((a, b) => Number(a.slice(prefix.length + 1)) - Number(b.slice(prefix.length + 1)));
	const functionIndices = new Map();
	for (const name of names('f')) {
		const fn = exports[name], index = Number(name.slice(prefix.length + 1));
		if (index >= budget || typeof fn !== 'function') throw -58;
		functionIndices.set(fn, functionIndices.has(fn) ? -1 : index);
	}
	const globals = names('g').map(name => exports[name].value);
	const tables = names('t').map(name => exports[name]);
	const memory = new Uint8Array(exports.memory.buffer);
	const entries = tables.reduce((count, table) => count + table.length, 0);
	if ([globals.length, tables.length, entries, indexed.data, indexed.elements].some(count => count > budget)) throw -48;
	const globalSize = globals.reduce((size, value) => size + (typeof value === 'bigint' ? 9 : 5), 0);
	const bytes = new Uint8Array(76 + globalSize + 4 * (tables.length + entries) + indexed.data + indexed.elements + memory.length);
	const view = new DataView(bytes.buffer);
	let pos = 4;
	const word = value => { view.setUint32(pos, value, true); pos += 4; };
	bytes.set([65, 83, 74, 49]); // ASJ1
	for (const value of [saved.data, saved.length, saved.stack]) word(value);
	bytes.set([65, 83, 70, 75], pos); // ASFK
	pos += 4;
	word(1);
	bytes.set(indexed.digest, pos);
	pos += 32;
	for (const value of [memory.length, globals.length, tables.length, indexed.data, indexed.elements]) word(value);
	for (const value of globals) {
		if (typeof value === 'bigint') {
			bytes[pos++] = 2;
			view.setBigUint64(pos, BigInt.asUintN(64, value), true);
			pos += 8;
		} else {
			bytes[pos++] = 1;
			word(value);
		}
	}
	for (const table of tables) {
		word(table.length);
		for (let slot = 0; slot < table.length; slot++) {
			const fn = table.get(slot);
			const index = fn === null ? 0xffffffff : functionIndices.get(fn);
			if (index === undefined || index < 0) throw -58;
			word(index);
		}
	}
	bytes.fill(1, pos, pos + indexed.data + indexed.elements);
	bytes.set(memory, pos + indexed.data + indexed.elements);
	return bytes;
}

function runProcessModule(module, args, cwd, tty, env, generation, ownedPreopens, indexed) {
	const unsupported = -58;
	const maxForkMemory = 32 * 1024 * 1024;
	const processImportsUsed = new Set(WebAssembly.Module.imports(module)
		.filter(entry => entry.module === 'ashell_v1').map(entry => entry.name));
	const registeredSpawn = Boolean(indexed) || processImportsUsed.has('process_spawn_at') || processImportsUsed.has('process_exec_at');
	ownedPreopens ||= registeredSpawn || processImportsUsed.has('process_tty');
	const environment = () => Array.isArray(env) ? env : Object.entries(env).map(([name, value]) => name + '=' + value);
	const execSwitch = {};
	let imageSwitch;
	const readOnly = new Set(['args_get', 'args_sizes_get', 'environ_get', 'environ_sizes_get',
		'clock_time_get', 'clock_res_get', 'fd_fdstat_get', 'fd_filestat_get', 'proc_exit']);

	function makeRun(prelude) {
		const wasi = new WASI({
			preopens: {'.': cwd, '/': '/'},
			args,
			envVector: environment,
			bindings: { ...browserBindings, fs: new WasmFs().fs },
		});
		if (tty !== 1) wasi.bindings.isTTY = () => false;
		const streams = prelude?.streams ?? new Map([0, 1, 2].map(fd => [wasi.FD_MAP.get(fd), fd]));
		if (prelude) wasi.FD_MAP = new Map(prelude.fds);
		const closeOnExec = new Set(prelude?.closeOnExec);
		let instance, capture, result;
		const processes = processImports(wasi, () => instance?.exports.memory, environment, generation, prelude,
			closeOnExec, ownedPreopens, registeredSpawn, (bytes, nextArgs, nextEnv) => {
				let nextModule, nextInstance;
				try {
					nextModule = new WebAssembly.Module(bytes);
					// A start section can call imports before exec commits. A
					// WASI command starts explicitly at its exported _start.
					if (indexedSegmentCounts(bytes).hasStart) throw -45;
					nextInstance = new WebAssembly.Instance(nextModule, { ...wasi.getImports(nextModule), ashell_v1: processes });
					const { _start, memory } = nextInstance.exports;
					if (typeof _start !== 'function' || _start.length !== 0 || !(memory instanceof WebAssembly.Memory)) throw -45;
				} catch (error) {
					throw Number.isInteger(error) ? error : -45;
				}
				return () => {
					imageSwitch = { module: nextModule, instance: nextInstance, bytes, args: nextArgs, env: nextEnv };
					throw execSwitch;
				};
			});
		processes.process_fork = (data, length) => {
			const exports = instance?.exports;
			if (!exports) return unsupported;
			data >>>= 0;
			length >>>= 0;
			if (result !== undefined) {
				if (exports.asyncify_get_state() !== 2 || data !== capture.data || length !== capture.length) {
					throw new Error('invalid fork rewind');
				}
				exports.asyncify_stop_rewind();
				const value = result;
				result = capture = undefined;
				return value;
			}
			if (prelude || capture || !(exports.__stack_pointer instanceof WebAssembly.Global) ||
				!['start_unwind', 'stop_unwind', 'start_rewind', 'stop_rewind', 'get_state']
					.every(name => typeof exports['asyncify_' + name] === 'function')) return unsupported;
			const buffer = exports.memory?.buffer;
			if (!(buffer instanceof ArrayBuffer)) return unsupported; // No shared memory.
			if (buffer.byteLength > maxForkMemory) return -48;
			if (!data || data % 4 || length < 8 || data + length > buffer.byteLength || exports.asyncify_get_state() !== 0) return -28;
			const view = new DataView(buffer);
			view.setUint32(data, data + 8, true);
			view.setUint32(data + 4, data + length, true);
			capture = {data, length, stack: exports.__stack_pointer.value};
			exports.asyncify_start_unwind(data);
			return 0; // Not observed by instrumented code while unwinding.
		};
		const imports = wasi.getImports(module);
		if (prelude) {
			// Child close and dup2 only change borrowed entries in the local map.
			// Never let a prelude call path_open, fd_write or other external I/O.
			const preview = imports.wasi_snapshot_preview1;
			for (const name of Object.keys(preview)) {
				if (!readOnly.has(name)) preview[name] = () => -unsupported;
			}
			preview.fd_close = fd => {
				closeOnExec.delete(fd >>> 0);
				return wasi.FD_MAP.delete(fd >>> 0) ? 0 : 8;
			};
		}
		instance = new WebAssembly.Instance(module, { ...imports, ashell_v1: processes });
		return {
			get capture() { return capture; },
			get exports() { return instance.exports; },
			start: () => wasi.start(instance),
			replace(next) {
				module = next.module;
				args.splice(0, args.length, ...next.args);
				env = next.env;
				instance = next.instance;
				capture = result = undefined;
			},
			rewind(saved, value) {
				capture = saved;
				result = value;
				instance.exports.__stack_pointer.value = saved.stack;
				instance.exports.asyncify_start_rewind(saved.data);
				wasi.start(instance);
			},
			cloneBranch(saved) {
				const exports = instance.exports;
				if (exports.asyncify_get_state() !== 1) throw new Error('invalid fork unwind');
				exports.asyncify_stop_unwind();
				const view = new DataView(exports.memory.buffer);
				const cursor = view.getUint32(saved.data, true);
				if (cursor < saved.data + 8 || cursor > saved.data + saved.length ||
					view.getUint32(saved.data + 4, true) !== saved.data + saved.length) return -28;
				if (view.byteLength > maxForkMemory) return -48;
				if (indexed) {
					try { return processes.forkIndexed(indexed.image, indexedForkCheckpoint(exports, saved, indexed), args); }
					catch (error) { return Number.isInteger(error) ? error : unsupported; }
				}
				const childPrelude = {fds: wasi.FD_MAP, streams, closeOnExec, admitted: 0, execError: unsupported};
				try {
					const child = makeRun(childPrelude);
					const pages = (exports.memory.buffer.byteLength - child.exports.memory.buffer.byteLength) / 65536;
					if (pages > 0) child.exports.memory.grow(pages);
					new Uint8Array(child.exports.memory.buffer).set(new Uint8Array(exports.memory.buffer));
					child.rewind(saved, 0);
				} catch (error) {
					if (error === childPrelude) return childPrelude.admitted || -29;
					if (!(error instanceof WASIExitError)) return unsupported;
				}
				return childPrelude.execError;
			},
		};
	}

	const parent = makeRun();
	function run() {
		for (;;) {
			try {
				parent.start();
				while (parent.capture) {
					const saved = parent.capture;
					parent.rewind(saved, parent.cloneBranch(saved));
				}
			} catch (error) {
				if (error !== execSwitch) throw error;
			}
			if (!imageSwitch) return;
			const next = imageSwitch;
			imageSwitch = undefined;
			if (WebAssembly.Module.exports(next.module).some(({name}) => name === '__ashell_fork_v1_memory')) {
				return crypto.subtle.digest('SHA-256', next.bytes).then(digest => {
					indexed = { image: next.bytes, digest: new Uint8Array(digest), ...indexedSegmentCounts(next.bytes) };
					parent.replace(next);
					return run();
				});
			}
			indexed = undefined;
			parent.replace(next);
		}
	}
	return run();
}

// bufferString: program in base64 format
// args: arguments (argv[argc])
// stdinBuffer: standard input
// cwd: current working directory
async function executeWebAssemblyWorker(bufferString, args, cwd, tty, env, generation, ownedPreopens) {
	commandGeneration = generation;
	// Input: base64 encoded binary wasm file
	if (typeof window !== 'undefined') {
		if (!('WebAssembly' in window)) {
			window.webkit.messageHandlers.aShell.postMessage('WebAssembly not supported');
			return;
		}
	}
	var arrayBuffer = base64DecToArr(bufferString); 
	// Experiment: don't call lowerI64Imports, see if that works.
	const loweredWasmBytes = arrayBuffer; // lowerI64Imports(arrayBuffer);
	var errorMessage = '';
	var errorCode = 0; 
	// TODO: link with other libraries/frameworks? impossible, I guess.
	try {
		const module = new WebAssembly.Module(loweredWasmBytes);
		let indexed;
		if (WebAssembly.Module.exports(module).some(({name}) => name === '__ashell_fork_v1_memory')) {
			const image = new Uint8Array(loweredWasmBytes);
			const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', image));
			indexed = { image, digest, ...indexedSegmentCounts(image) };
		}
		const switching = runProcessModule(module, args, cwd, tty, env, generation, ownedPreopens, indexed);
		if (switching) await switching;
	}
	catch (error) {
		// WASI returns an error even in some cases where things went well. 
		// We find the type of the error, and return the appropriate error message
		// This line must be commented on release (it breaks tlmgr):
		// console.log("Wasm error: " + error.message + " Error code: " + error.code);
		if (error instanceof WASIExitError) {
			// The browser binding implements ordinary proc_exit by throwing.
			errorCode = error.code;
		} else if (error.code === undefined) {
			errorCode = 1; 
			errorMessage = 'wasm: ' + error;
		} else if (error.code != null) { 
			// Numerical error code. Send the return code back to Swift.
			errorCode = error.code;
			if (errorCode > 0) 
				errorMessage = error.message;
		} else {
			errorCode = 1; 
		}
	}
	postMessage(["commandTerminated", errorCode, errorMessage, generation]);
}

onmessage = (e) => {
	if (typeof sharedArray === 'undefined') {
		sharedArray = new Int32Array(e.data[5]);
	}
	executeWebAssemblyWorker(e.data[0], e.data[1], e.data[2], e.data[3], e.data[4], e.data[6], e.data[7]);
}
