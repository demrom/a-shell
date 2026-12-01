// Exercise the browser guest with real Wasmer; replace only the external WebKit prompt.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const vm = require('node:vm');

const [resources, fixture, mode = 'pipe', scripts = path.resolve(__dirname, '../..'), replacement] = process.argv.slice(2);
assert.ok(resources && fixture && ['pipe', 'popen', 'table', 'errors', 'flags', 'fork-exec-rejected', 'preopen', 'offset', 'registered', 'root-create', 'root-exec-at', 'identity', 'identity-same', 'wait3', 'dup', 'tty', 'tty-redirect'].includes(mode), 'Usage: node webview-fd.cjs RESOURCES GUEST_WASM [MODE [SCRIPTS_DIR [REPLACEMENT_WASM]]]');
const execImage = mode === 'root-exec-at' ? fs.readFileSync(replacement) : null;
const requireBundle = createRequire(path.resolve(resources, 'wasm_worker_wasm.js'));
const load = (context, name) => vm.runInContext(fs.readFileSync(path.join(scripts, name), 'utf8'), context);
const calls = [];
const requests = [];
// Use distinct values, including high bits, to catch signed or reordered IDs.
const identityMode = mode === 'identity' || mode === 'identity-same';
const identities = mode === 'identity-same' ? [501, 501, 20, 20] : [501, 0xf0000001, 20, 0x80000002];
let worker, terminal;
let bytes = Buffer.alloc(0);
const open = new Set();
const stdout = [];
const capabilityTest = mode === 'preopen' || mode === 'offset' || mode === 'registered';
let fileOffset = 0n;
let foreground = 128;
let attributes = Buffer.alloc(44);
attributes.writeUInt32LE(0x108, 12); // ICANON | ECHO
attributes[16] = 4; // VEOF
const fileContents = Buffer.from('RS ');
const stat = (mode, size) => `stat(st_mode: ${mode}, st_ino: 42, st_nlink: 1, st_size: ${size}, ` +
    'st_atimespec: timespec(tv_sec: 1, tv_nsec: 0), st_mtimespec: timespec(tv_sec: 1, tv_nsec: 0), ' +
    'st_ctimespec: timespec(tv_sec: 1, tv_nsec: 0))';
const page = vm.createContext({
    Tarp: { require() {} },
    require: requireBundle,
    TextEncoder,
    Worker: class {
        constructor() { worker = this; }
        postMessage(args) { this.args = args; }
    },
    prompt(message) {
        const prefix = 'ashell-process\n';
        if (!message.startsWith(prefix)) {
            const [kind, op, value, payload, length, ...rest] = message.split('\n');
            assert.equal(kind, 'libc');
            if (op === 'commandTerminated') {
                terminal = { status: Number(value), diagnostic: [payload, length, ...rest].filter(v => v !== undefined).join('\n') };
                if (mode === 'registered' && terminal.status === 0) {
                    assert.deepEqual([...open], [204]); // Private cwd is cleaned up with the host generation.
                    open.delete(204);
                }
                return '';
            }
            if (execImage && op === 'fstat') {
                assert.equal(value, '202');
                assert.ok(open.has(202));
                return stat(33261, execImage.length); // 0100755
            }
            if (capabilityTest && op === 'fstat') {
                const handle = Number(value);
                assert.ok(open.has(handle));
                return handle >= 202 ? stat(33188, mode === 'offset' ? 3 : 1) : stat(16832, 0);
            }
            if (mode === 'root-create') {
                if (op === 'open') {
                    assert.equal(value, 'root-created.txt');
                    assert.equal(Number(payload), 1 | 512 | 2048); // Darwin O_WRONLY | O_CREAT | O_EXCL
                    if (bytes.length !== 0) return '-17'; // Darwin EEXIST
                    assert.equal(open.size, 0);
                    open.add(202);
                    return '202';
                }
                assert.equal(value, '202');
                assert.ok(open.has(202));
                if (op === 'fstat') return stat(33188, bytes.length);
                if (op === 'write') {
                    assert.equal(rest[0], '0');
                    bytes = Buffer.from(payload.split(',').map(Number));
                    assert.equal(bytes.length, Number(length));
                    return length;
                }
                assert.equal(op, 'close');
                open.delete(202);
                return '0';
            }
            if (mode === 'table') {
                if (op === 'stat') {
                    assert.equal(value, '/tmp');
                    return 'stat(st_mode: 16832, st_ino: 42, st_nlink: 1, st_size: 0, ' +
                        'st_atimespec: timespec(tv_sec: 1, tv_nsec: 0), st_mtimespec: timespec(tv_sec: 1, tv_nsec: 0), ' +
                        'st_ctimespec: timespec(tv_sec: 1, tv_nsec: 0))';
                }
                if (op === 'open') {
                    assert.match(value, /(^|\/)fixture$/);
                    return '91';
                }
                if (op === 'fstat') {
                    assert.equal(value, '91');
                    return 'stat(st_mode: 33188)';
                }
                if (op === 'close') {
                    assert.ok(value === '0' || value === '91');
                    return '0';
                }
            }
            assert.equal(op, 'write');
            assert.equal(value, '1');
            stdout.push(...payload.split(',').map(Number));
            return length;
        }
        const request = JSON.parse(message.slice(prefix.length));
        assert.equal(request.generation, '19');
        if (request.op === 'terminal-stdio') {
            assert.ok([0, 1, 2].includes(request.fd));
            return '0 0'; // This fixture's legacy stdio is not duplex.
        }
        calls.push(request.op);
        requests.push(request);
        switch (request.op) {
        case 'tty': {
            assert.ok(mode === 'tty' || mode === 'tty-redirect');
            assert.ok(request.fd === 0 || request.fd === 1);
            if (mode === 'tty-redirect') return '-59 0';
            switch (request.flags) {
            case 0: return `0 0 ${attributes.toString('base64')}`;
            case 1:
                assert.equal(request.signal, 0);
                attributes = Buffer.from(request.data, 'base64');
                assert.equal(attributes.length, 44);
                assert.equal(attributes[16], 4);
                assert.deepEqual([attributes.readUInt32LE(36), attributes.readUInt32LE(40)],
                    attributes.readUInt32LE(12) & 8 ? [0, 0] : [9600, 38400]);
                return '0 0';
            case 2: return `0 ${foreground}`;
            case 3:
                if (request.signal === 999) return '-63 0';
                assert.ok(request.signal === 128 || request.signal === 129);
                foreground = request.signal;
                return '0 0';
            default: assert.fail(`Unexpected terminal operation: ${request.flags}`);
            }
            break;
        }
        case 'identity': {
            assert.ok(identityMode);
            const bytes = Buffer.alloc(16);
            identities.forEach((value, i) => bytes.writeUInt32LE(value, 4 * i));
            return `0 0 ${bytes.toString('base64')}`;
        }
        case 'preopens':
            assert.ok(capabilityTest || execImage || mode === 'tty' || mode === 'tty-redirect');
            assert.equal(open.size, 0);
            open.add(200);
            open.add(201);
            return '0 200 201';
        case 'open-cwd-at':
            assert.equal(mode, 'registered');
            assert.equal(request.fd, 203);
            assert.equal(request.path, 'nested');
            open.add(204);
            return '0 204';
        case 'open-at':
            if (execImage) {
                assert.ok(open.has(203));
                assert.equal(request.fd, 203);
                assert.equal(request.flags, 4); // Darwin O_NONBLOCK
                if (request.path === 'absent') return '-44 0';
                assert.equal(request.path, 'replacement');
                open.add(202);
                return '0 202';
            }
            assert.ok(capabilityTest);
            assert.equal(request.fd, 200);
            assert.ok(open.has(request.fd));
            assert.equal(request.flags, mode === 'offset' ? 2 : 0);
            if (request.path === '../outside') return '-76 0';
            assert.equal(request.path, 'fixture');
            open.add(202);
            return '0 202';
        case 'stat-at':
            assert.equal(mode, 'preopen');
            assert.equal(request.fd, 200);
            assert.ok(open.has(request.fd));
            assert.equal(request.path, 'fixture');
            assert.equal(request.follow, true);
            return `0 0 ${Buffer.from(stat(33188, 1)).toString('base64')}`;
        case 'pipe':
            if (mode === 'dup' && calls.length === 2) {
                open.add(110);
                open.add(111);
                return '0 110 111';
            }
            if (mode === 'errors' && calls.length === 1) {
                open.add(104);
                return '0 104 malformed';
            }
            open.add(100);
            open.add(101);
            return '0 100 101';
        case 'dup': {
            if (mode === 'registered' || execImage) {
                assert.equal(request.fd, 200);
                assert.ok(open.has(200));
                open.add(203);
                return '0 203';
            }
            if (mode === 'offset') {
                assert.equal(request.fd, 202);
                assert.ok(open.has(202));
                open.add(203);
                return '0 203';
            }
            if (mode === 'dup') {
                assert.equal(request.fd, 111);
                assert.ok(open.has(111));
                const alias = open.has(102) ? 103 : 102;
                open.add(alias);
                return `0 ${alias}`;
            }
            const source = mode === 'errors' ? 100 : 101;
            assert.equal(request.fd, source);
            assert.ok(open.has(source));
            open.add(102);
            return '0 102';
        }
        case 'write':
            if (mode === 'offset') {
                assert.ok(request.fd >= 202 && open.has(request.fd));
                const offset = request.offset === undefined ? fileOffset : BigInt(request.offset);
                const chunk = Buffer.from(request.data, 'base64');
                assert.equal(chunk.length, 1);
                chunk.copy(fileContents, Number(offset));
                if (request.offset === undefined) fileOffset++;
                return '0 1';
            }
            assert.equal(request.fd, 102);
            assert.ok(open.has(102) && !open.has(mode === 'dup' ? 111 : 101));
            bytes = Buffer.from(request.data, 'base64');
            return `0 ${bytes.length}`;
        case 'spawn':
            if (mode === 'wait3') {
                assert.equal(request.path, 'sh');
                assert.deepEqual(request.argv, ['sh', '-c', 'exit 7']);
                assert.deepEqual(request.streams, [0, 1, 2]);
                return '0 23';
            }
            if (mode === 'fork-exec-rejected') {
                assert.equal(request.path, '');
                assert.deepEqual(request.argv, ['']);
                return '-28 0'; // EINVAL; the broker rejects an empty executable name.
            }
            assert.equal(mode, 'popen');
            assert.deepEqual(request.streams, [0, 101, 2]);
            assert.equal(request.path, 'dash');
            assert.ok(open.has(100) && open.has(101));
            bytes = Buffer.from('process-popen-ok\n');
            return '0 23';
        case 'spawn-at':
            assert.equal(mode, 'registered');
            assert.equal(request.cwd, 204);
            assert.equal(request.directory, 204);
            assert.ok(!open.has(200));
            assert.deepEqual(request.argv, ["literal 'argv zero'", '']);
            assert.deepEqual(request.env, ['REPEATED=one', 'REPEATED=two']);
            assert.deepEqual(request.slots, [
                { slot: 1, handle: 101, directory: false, access: 512 },
                { slot: 2, handle: 2, directory: false, access: 512 },
                { slot: 4, handle: 201, directory: true, access: 0, label: '/' },
            ]);
            if (request.path === 'absent') return '-44 0';
            if (request.path === 'bad') return '-45 0';
            assert.equal(request.path, 'guest');
            bytes = Buffer.from('B');
            return '0 128';
        case 'wait':
            if (mode === 'wait3') {
                assert.equal(request.child, -1);
                const ordinal = calls.filter(op => op === 'wait').length;
                // The host always polls; blocking wait3 repeats a zero poll.
                return ['0 0', '0 0', '23 1792', '-12 0'][ordinal - 1];
            }
            if (mode === 'registered') {
                assert.equal(request.child, 128);
                return requests.filter(request => request.op === 'wait').length === 1 ? '128 32512' : '-12 0';
            }
            assert.equal(mode, 'popen');
            assert.equal(request.child, 23);
            assert.equal(open.size, 0);
            return '23 1792';
        case 'seek': {
            assert.equal(mode, 'offset');
            assert.ok(request.fd >= 202 && open.has(request.fd));
            assert.equal(typeof request.offset, 'string');
            fileOffset = (request.whence === 1 ? fileOffset : 0n) + BigInt(request.offset);
            return `0 ${fileOffset}`;
        }
        case 'read': {
            if (execImage) {
                assert.equal(request.fd, 202);
                assert.ok(open.has(202));
                const offset = Number(request.offset);
                const chunk = execImage.subarray(offset, offset + request.length);
                return `0 ${chunk.length} ${chunk.toString('base64')}`;
            }
            if (capabilityTest && mode !== 'registered') {
                assert.ok(request.fd >= 202 && open.has(request.fd));
                const offset = request.offset === undefined ? fileOffset : BigInt(request.offset);
                const chunk = fileContents.subarray(Number(offset), Number(offset) + request.length);
                if (request.offset === undefined) fileOffset += BigInt(chunk.length);
                return chunk.length ? `0 ${chunk.length} ${chunk.toString('base64')}` : '0 0';
            }
            const source = mode === 'dup' ? 110 : 100;
            assert.equal(request.fd, source);
            assert.ok(open.has(source) && !open.has(102));
            const chunk = bytes.subarray(0, request.length);
            bytes = bytes.subarray(chunk.length);
            return chunk.length ? `0 ${chunk.length} ${chunk.toString('base64')}` : '0 0';
        }
        case 'close':
            if (!open.delete(request.fd)) {
                assert.equal(mode, 'errors');
                return '-8 0';
            }
            return mode === 'errors' && request.fd === 101 ? '-29 0' : '0 0';
        default:
            assert.fail(`Unexpected process request: ${request.op}`);
        }
    },
});
if (mode === 'registered') {
    // The synchronous VM fixture supplies the real reply shape without
    // scheduling a microtask while Atomics.wait is on the same Node thread.
    page.webkit = { messageHandlers: { aShellProcess: { postMessage(payload) {
        assert.equal(JSON.parse(payload).generation, '19');
        return { then(resolve) { resolve(page.prompt('ashell-process\n' + payload)); } };
    } } } };
}
load(page, 'wasm_withWorker.js');
page.ashellProcessGeneration = '19';
const args = identityMode ? ['identity', ...identities.map(String)] : ({ tty: ['tty', '128', '129'],
    'tty-redirect': ['tty', '-'] })[mode] ?? ['pipe'];
page.executeWebAssembly(fs.readFileSync(fixture).toString('base64'), args, '/tmp', 0,
    { PATH: '/bin' }, { ownedPreopens: capabilityTest && mode !== 'registered' });
const guest = vm.createContext({
    ArrayBuffer, WebAssembly, TextDecoder, TextEncoder, atob, btoa,
    importScripts() {},
    Tarp: { require() {} },
    require: requireBundle,
    self: {},
    postMessage(data) { worker.onmessage({ data }); },
});
load(guest, 'wasm_worker_wasm.js');
// Node loads Wasmer's CommonJS module outside the worker VM; WebKit loads it inside.
globalThis.prompt = guest.prompt;
try {
    guest.onmessage({ data: worker.args });
} finally {
    delete globalThis.prompt;
}
assert.deepEqual(terminal, { status: execImage ? 37 : 0, diagnostic: '' }, `guest ended after ${JSON.stringify(requests)}`);
if (execImage || mode === 'tty' || mode === 'tty-redirect') {
    // Generation teardown owns the two preopens and any private cwd.
    assert.deepEqual([...open], execImage ? [200, 201, 203] : [200, 201]);
    open.clear();
}
const expected = {
    tty: ['process-tty-ok\n'],
    'tty-redirect': ['process-tty-redirect-ok\n'],
    identity: ['process-identity-ok\n', Array(18).fill('identity')],
    'identity-same': ['process-identity-ok\n', Array(18).fill('identity')],
    dup: ['process-dup-ok\n', ['pipe', 'pipe', 'close', 'dup', 'dup', 'close', 'close', 'dup', 'close', 'write', 'close', 'read', 'read', 'close', 'close']],
    wait3: ['process-wait3-ok\n', ['spawn', ...Array(4).fill('wait')]],
    pipe: ['process-pipe-ok\n', ['pipe', 'dup', 'close', 'write', 'close', 'read', 'read', 'close']],
    popen: ['process-popen-ok\n', ['pipe', 'spawn', 'close', 'read', 'read', 'close', 'wait']],
    table: ['process-fd-table-ok\n', ['pipe', 'dup', 'close', 'close', 'close']],
    'root-create': ['', []],
    'root-exec-at': ['ER\n', ['preopens', 'dup', 'open-at', 'open-at', 'read', 'close']],
    errors: ['process-fd-errors-ok\n', ['pipe', 'close', 'pipe', 'close', 'dup', 'close', 'close']],
    flags: ['process-fd-flags-ok\n', ['pipe', 'dup', 'close', 'dup', 'close', 'close', 'close']],
    'fork-exec-rejected': ['process-fork-exec-rejected\n', ['spawn']],
    preopen: ['process-webview-preopen-ok\n', ['preopens', 'stat-at', 'open-at', 'read', 'close', 'open-at', 'close', 'close']],
    registered: ['process-webview-held-spawn-ok\n', ['preopens', 'dup', 'open-cwd-at', 'close', 'close', 'pipe', 'spawn-at', 'spawn-at', 'spawn-at',
        'close', 'close', 'wait', 'wait', 'read', 'read', 'close']],
    offset: ['process-webview-native-offset-ok\n', ['preopens', 'open-at', 'dup', 'read', 'read', 'read', 'seek',
        'write', 'write', 'seek', 'seek', 'seek', 'seek', 'read', 'close', 'close', 'close', 'close']],
};
assert.equal(Buffer.from(stdout).toString(), expected[mode][0]);
if (expected[mode][1]) assert.deepEqual(calls, expected[mode][1]);
assert.equal(open.size, 0);
if (mode === 'root-create') assert.equal(bytes.toString(), 'process-root-create-ok\n');
console.log(`Wasmer ${mode} passed`);
