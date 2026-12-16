// SPDX-License-Identifier: 0BSD
// Run both real WASI guests with a stand-in for the external process host.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { WASI } = require('node:wasi');

const moduleImage = new WebAssembly.Module(fs.readFileSync(process.argv[2]));
const childImage = process.argv[4] ? new WebAssembly.Module(fs.readFileSync(process.argv[4])) : moduleImage;
const term = 1 << (15 - 1); // SIGTERM is 15 in the Preview 1 signal ABI.

function run(args, signals, image = moduleImage) {
    const mode = args[1];
    const pathLimit = mode.startsWith('path-limit-');
    const group = mode.startsWith('group-');
    const legacy = mode === 'group-legacy-hup';
    const fileActions = pathLimit || mode.startsWith('limit-') ? 4096 : 0;
    const overrides = ['ignore', 'default', 'missing', 'denied', 'limit-changed', 'limit-explicit'].includes(mode)
        || pathLimit || group;
    const lookups = [];
    let nativeCalls = 0;
    let childStatus;
    const wasi = new WASI({ version: 'preview1', args, returnOnExit: true });
    const instance = new WebAssembly.Instance(image, {
        wasi_snapshot_preview1: wasi.wasiImport,
        ashell_v1: {
            process_control(operation, word) {
                if (operation === 10) return Number(legacy);
                if (operation === 11) {
                    if (legacy && word > 0) return -58;
                    if (legacy) return term;
                    return signals[word >>> 1] >>> ((word % 2) * 16) & 0xffff;
                }
                return -58;
            },
            process_spawn_at(directory, path, length, argv, argc, _env, _envc, actions, count, childOut) {
                const memory = instance.exports.memory.buffer;
                const view = new DataView(memory);
                const string = (address, size) => Buffer.from(memory, address, size).toString();
                const name = string(path, length);
                lookups.push(name);
                assert.equal(directory, 0x7fffffff);
                assert.equal(count, fileActions + (overrides ? 3 : 0));
                for (let i = 0; i < fileActions; i++) {
                    const address = actions + i * 12;
                    assert.deepEqual([0, 4, 8].map(offset => view.getUint32(address + offset, true)), [1, 0, 0]);
                }
                let childSignals = signals;
                if (overrides) {
                    const words = Array.from({ length: 9 }, (_, i) =>
                        view.getUint32(actions + fileActions * 12 + i * 4, true));
                    const ignored = legacy ? 1 : group || mode === 'ignore' || mode === 'limit-changed' ? term : 0;
                    const blocked = legacy || mode === 'default' ? 0 : term;
                    const [groupMode, pgid] = mode === 'group-pgroup' ? [1, 37] : group ? [2, 0] : [0, 0];
                    assert.deepEqual(words, [3, groupMode, pgid, 4, blocked, 0, 5, ignored, 0]);
                    childSignals = words.slice(3).filter((_, i) => i % 3 !== 0);
                }
                if (name === 'fixture-path/sh' && mode === 'path-limit-invalid') return -45; // ENOEXEC.
                if (name !== './spawn-overlay.wasm' && !(name === 'fixture-path/sh' && mode === 'path-limit-image')) {
                    const unreadable = mode === 'path-limit-unreadable' && name === 'fixture-path/sh';
                    return unreadable || name === 'fixture-path/denied-name' ? -2 : -44; // EACCES, ENOENT.
                }
                const childArgs = Array.from({ length: argc }, (_, i) =>
                    string(view.getUint32(argv + i * 8, true), view.getUint32(argv + i * 8 + 4, true)));
                childStatus = run(childArgs, childSignals, childImage);
                view.setInt32(childOut, 23, true);
                return 0;
            },
            process_spawn(path, length, _argv, _argc, _env, _envc, actions, count, flags, childOut) {
                nativeCalls++;
                const memory = instance.exports.memory.buffer;
                const view = new DataView(memory);
                const name = Buffer.from(memory, path, length).toString();
                assert.deepEqual(lookups, ['fixture-path/' + name, 'missing-directory/' + name]);
                assert.equal(flags, 1);
                assert.equal(count, fileActions);
                for (let i = 0; i < count; i++) {
                    const address = actions + i * 12;
                    assert.deepEqual([0, 4, 8].map(offset => view.getUint32(address + offset, true)), [1, 0, 0]);
                }
                if (mode === 'path-limit-missing' || mode === 'path-limit-denied') return -44;
                assert.ok(['native', 'path-limit-native', 'path-limit-unreadable'].includes(mode));
                assert.equal(name, 'sh');
                childStatus = 17;
                view.setInt32(childOut, 23, true);
                return 0;
            },
            process_wait(pid, flags, status) {
                assert.equal(pid, 23);
                assert.equal(flags, 0);
                new DataView(instance.exports.memory.buffer).setInt32(status, childStatus << 8, true);
                return pid;
            },
        },
    });
    const status = wasi.start(instance);
    if (status === 0) {
        if (['path-limit-image', 'path-limit-invalid'].includes(mode)) assert.deepEqual(lookups, ['fixture-path/sh']);
        if (['missing', 'denied'].includes(mode)) {
            const name = mode + '-name';
            assert.deepEqual(lookups, ['fixture-path/' + name, 'missing-directory/' + name]);
        }
        assert.equal(nativeCalls, ['native', 'path-limit-native', 'path-limit-unreadable',
            'path-limit-missing', 'path-limit-denied'].includes(mode) ? 1 : 0);
    }
    return status;
}

const mode = process.argv[3];
const modes = ['ignore', 'default', 'missing', 'denied', 'native', 'limit-default', 'limit-inherited',
    'limit-changed', 'limit-explicit', 'path-limit-native', 'path-limit-image', 'path-limit-invalid',
    'path-limit-missing', 'path-limit-denied', 'path-limit-unreadable', 'group-session', 'group-pgroup', 'group-legacy-hup'];
assert.ok(modes.includes(mode));
const signals = ['default', 'limit-inherited', 'group-session', 'group-pgroup'].includes(mode) ? [term, 0, term, 0]
    : mode === 'limit-explicit' ? [0, 0, term, 0] : [0, 0, 0, 0];
process.exitCode = run(['spawn-overlay', mode], signals);
