// SPDX-License-Identifier: 0BSD
'use strict';
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');

const [modulePath, tracePath, ...options] = process.argv.slice(2);
assert(modulePath && tracePath, 'usage: node fork-latency-summary.cjs MODULE TRACE [MIB] [--asw2-page=BYTES]');
let expectedMiB;
let pageBytes;
for (const option of options) {
    const page = /^--asw2-page=(\d+)$/.exec(option);
    if (page && pageBytes === undefined) {
        pageBytes = Number(page[1]);
        assert(Number.isSafeInteger(pageBytes) && pageBytes >= 4096 && pageBytes <= 65536 && Number.isInteger(Math.log2(pageBytes)),
            'ASW2 page size must be a power of two between 4096 and 65536 bytes');
    } else {
        assert(expectedMiB === undefined && /^(1|8|32)$/.test(option), `unexpected option: ${option}`);
        expectedMiB = Number(option);
    }
}
const wat = execFileSync('wasm-tools', ['print', modulePath], { encoding: 'utf8', maxBuffer: 64 * 2 ** 20 });
// ASJ1/ASW1 (16 bytes) + ASFK v1 (60-byte header). Count the payload
// fields in the validated module; the fixture does not grow tables.
assert(!/^\s*table\.grow\b/m.test(wat), 'table can change size');
let overhead = 76;
for (const [, type] of wat.matchAll(/^  \(global \(;\d+;\) \(mut (i32|i64)\)/gm))
    overhead += type === 'i32' ? 5 : 9;
for (const [, length] of wat.matchAll(/^  \(table \(;\d+;\) (\d+) /gm))
    overhead += 4 * (1 + Number(length));
overhead += [...wat.matchAll(/^  \((?:data|elem) \(;\d+;\)/gm)].length;
// ASW2 adds the metadata length and memory offset, then aligns the memory
// to a host page for mmap. ASW1 and ASJ1 keep the original dense envelope.
if (pageBytes !== undefined) overhead = Math.ceil((overhead + 8) / pageBytes) * pageBytes;

const pairs = new Map();
for (const line of fs.readFileSync(tracePath, 'utf8').trim().split('\n')) {
    const match = /^fork-latency ([PC]) ([1-9]\d*) (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)$/.exec(line);
    assert(match, `unexpected trace line: ${line}`);
    const [, side, pid, ...values] = match;
    const [bytes, before, after, low, high, wall] = values.map(BigInt);
    const pair = pairs.get(pid) ?? {};
    assert(!pair[side], `duplicate ${side} for PID ${pid}`);
    const epoch = 1_500_000_000_000_000_000n;
    assert(side === 'P' ? low <= high && wall >= epoch : low === 0n && high === 0n && wall === 0n && after >= epoch,
        `invalid clock record: ${line}`);
    pair[side] = { bytes, before, after, low, high, wall };
    pairs.set(pid, pair);
}
assert.equal(pairs.size, 22, 'expected one warm-up and 21 timed forks');
const samples = [...pairs].map(([pid, { P, C }]) => {
    assert(P && C && P.before === C.before && P.bytes === C.bytes, `invalid fork pair: ${pid}`);
    assert(P.high <= P.before && P.before <= P.after, `parent clock moved backward: ${pid}`);
    // A write's kernel mtime is inside its clock bracket. Convert the parent
    // start to native wall time before subtracting it from the child return.
    const min = C.after - (P.before - P.low + P.wall);
    const max = C.after - (P.before - P.high + P.wall);
    assert(max >= 0n, `child predates parent: ${pid}`);
    return { bytes: Number(P.bytes), parent: P.after - P.before, min, max };
});
const memory = samples[0].bytes;
assert(samples.every(sample => sample.bytes === memory), 'guest grew during sampling');
if (expectedMiB !== undefined) assert.equal(memory, Number(expectedMiB) * 2 ** 20);
const measured = samples.slice(1);
const median = values => values.sort((a, b) => a < b ? -1 : a > b ? 1 : 0)[values.length >> 1];
const ms = ns => Number(ns) / 1e6;
const childMin = median(measured.map(sample => sample.min));
const childMax = median(measured.map(sample => sample.max));
console.log(JSON.stringify({
    samples: measured.length,
    guestBytes: memory,
    snapshotBytes: memory + overhead,
    parentMs: ms(median(measured.map(sample => sample.parent))),
    childReadyMs: ms(childMin + childMax) / 2,
    childReadyBoundsMs: [ms(childMin), ms(childMax)],
}));
