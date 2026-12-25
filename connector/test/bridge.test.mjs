// Origin: wanda
import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';
import { createBridge, encodeFrame, frameReader } from '../src/bridge.mjs';
import { DECLARED, fakeBridge, tempDir } from './helpers.mjs';

const socket = () => path.join(tempDir(), 'b.sock');

function line(t, socketPath, options = {}) {
  const logs = [];
  const bridge = createBridge({ socketPath, log: (text) => logs.push(text), readyTimeoutMs: 500, ...options });
  bridge.start();
  t.after(() => bridge.close());
  return { bridge, logs };
}

const until = async (check) => {
  for (let i = 0; i < 500; i += 1) {
    if (check()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  assert.fail('it did not happen');
};

test('frames come out whole, however the bytes arrive', () => {
  const seen = [];
  const read = frameReader((message) => seen.push(message));
  const bytes = Buffer.concat([encodeFrame({ a: 1 }), encodeFrame({ b: 'é'.repeat(100) })]);
  for (const byte of bytes) read(Buffer.from([byte]));
  assert.deepEqual(seen, [{ a: 1 }, { b: 'é'.repeat(100) }]);
});

test('a frame over the limit is refused before it is held', () => {
  const read = frameReader(() => {}, 16);
  assert.throws(() => read(encodeFrame({ text: 'x'.repeat(100) })), /over the limit/);
});

test('a call gets its own answer, and the tools and access are the bridge’s', async (t) => {
  const socketPath = socket();
  const fake = await fakeBridge(t, socketPath, {
    access: 'edit',
    answer: (message) => ({ ok: true, status: 'ok', content: message.args.path }),
  });
  const { bridge } = line(t, socketPath);
  const [a, b] = await Promise.all([bridge.call('read', { path: 'a' }), bridge.call('read', { path: 'b' })]);
  assert.deepEqual([a.content, b.content], ['a', 'b']);
  assert.equal(bridge.access(), 'edit');
  assert.deepEqual(bridge.tools(), DECLARED);
  assert.deepEqual(
    fake.calls.map((c) => c.op),
    ['call', 'call'],
  );
});

test('a caller that goes away cancels its call', async (t) => {
  const socketPath = socket();
  const fake = await fakeBridge(t, socketPath, { answer: () => undefined });
  const { bridge } = line(t, socketPath);
  const gone = new AbortController();
  const answer = bridge.call('shell', {}, gone.signal);
  await until(() => fake.calls.length === 1);
  gone.abort();
  assert.equal((await answer).status, 'may_have_had_effects');
  assert.equal(fake.calls[1].op, 'cancel');
  assert.equal(fake.calls[1].target, fake.calls[0].id);
  const early = await bridge.call('shell', {}, gone.signal);
  assert.equal(early.status, 'not_executed');
  assert.equal(fake.calls.length, 2);
});

test('a line that drops answers what was open as unknown, and is opened again', async (t) => {
  const socketPath = socket();
  const first = await fakeBridge(t, socketPath, { answer: () => undefined });
  const { bridge } = line(t, socketPath);
  const open = bridge.call('shell', {});
  await until(() => first.calls.length === 1);
  await first.stop();
  assert.equal((await open).status, 'unknown');

  await fakeBridge(t, socketPath);
  await until(() => bridge.access() !== null);
  assert.equal((await bridge.call('read', {})).ok, true);
});

test('with no bridge, a call says that it did not run', async (t) => {
  const { bridge } = line(t, socket(), { readyTimeoutMs: 50 });
  const answer = await bridge.call('read', {});
  assert.deepEqual([answer.ok, answer.status], [false, 'not_executed']);
  assert.equal(bridge.access(), null);
});

test('a bridge that speaks another protocol is not used', async (t) => {
  const socketPath = socket();
  const fake = await fakeBridge(t, socketPath, { version: 2 });
  const { bridge, logs } = line(t, socketPath, { readyTimeoutMs: 300 });
  assert.equal((await bridge.call('read', {})).status, 'not_executed');
  assert.match(logs.join('\n'), /another protocol/);
  assert.equal(fake.calls.length, 0);
});

test('a bridge whose access is not one of the three is not used', async (t) => {
  const socketPath = socket();
  await fakeBridge(t, socketPath, { access: 'all' });
  const { bridge, logs } = line(t, socketPath, { readyTimeoutMs: 300 });
  assert.equal((await bridge.call('read', {})).status, 'not_executed');
  assert.equal(bridge.access(), null);
  assert.match(logs.join('\n'), /another protocol/);
});

test('asking for the state can be given up like a call', async (t) => {
  const socketPath = socket();
  await fakeBridge(t, socketPath);
  const { bridge } = line(t, socketPath);
  const gone = new AbortController();
  gone.abort();
  assert.equal((await bridge.status(gone.signal)).status, 'not_executed');
});
