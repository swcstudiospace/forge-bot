// Origin: wanda
import assert from 'node:assert/strict';
import test from 'node:test';
import { startConnector, TASK, TASK_TOKEN, testConfig } from './helpers.mjs';

const WRONG = 'wrong-task-token-0123456789-abcdefghij';
const NEW_TASK = { title: 'Fix the build', instructions: 'Make it green.', source: 'kanban' };

async function api(t, options) {
  const c = await startConnector(t, options);
  const send = (method, path, { token = TASK_TOKEN, body, ip } = {}) =>
    fetch(`${c.base}${path}`, {
      method,
      headers: {
        ...(token ? { authorization: `Bearer ${token}` } : {}),
        ...(body ? { 'content-type': 'application/json' } : {}),
        ...(ip ? { 'x-forwarded-for': ip } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    });
  return { c, send };
}

test('a creator makes a task, lists tasks and reads one', async (t) => {
  const { c, send } = await api(t);
  const created = await send('POST', '/tasks', { body: NEW_TASK });
  assert.equal(created.status, 201);
  assert.equal((await created.json()).title, NEW_TASK.title);
  const listed = await send('GET', '/tasks');
  assert.equal(listed.status, 200);
  assert.equal((await listed.json()).tasks[0].id, TASK.id);
  const got = await send('GET', `/tasks/${TASK.id}`);
  assert.equal(got.status, 200);
  assert.deepEqual(await got.json(), TASK);
  assert.deepEqual(
    c.fake.calls.map(({ id, ...message }) => message),
    [{ op: 'task_create', ...NEW_TASK }, { op: 'task_list' }, { op: 'task_get', task: TASK.id }],
  );
});

test('only the creator token opens the inbox', async (t) => {
  const { c, send } = await api(t);
  const { tokens } = await c.signIn();
  // Claude's own sign-in is not the creator's.
  for (const token of [null, WRONG, TASK_TOKEN.slice(0, -1), tokens.access_token]) {
    assert.equal((await send('POST', '/tasks', { token, body: NEW_TASK })).status, 401, String(token));
  }
  assert.equal(c.fake.calls.length, 0);
});

test('five wrong tokens lock the address out, and no other', async (t) => {
  const { c, send } = await api(t);
  for (let i = 0; i < 5; i += 1) await send('GET', '/tasks', { token: WRONG, ip: '2001:db8::7' });
  assert.equal((await send('GET', '/tasks', { ip: '2001:db8::7' })).status, 429);
  assert.equal(c.fake.calls.length, 0);
  assert.equal((await send('GET', '/tasks', { ip: '2001:db8::9' })).status, 200);
});

test('without a token in the settings there is no inbox', async (t) => {
  const { c, send } = await api(t, { env: { TASK_TOKEN: '' } });
  assert.equal((await send('GET', '/tasks')).status, 404);
  assert.equal((await send('GET', `/tasks/${TASK.id}`)).status, 404);
  assert.equal((await send('POST', '/tasks', { body: NEW_TASK })).status, 404);
  assert.equal(c.fake.calls.length, 0);
});

test('a short creator token stops the start', () => {
  assert.throws(() => testConfig({ TASK_TOKEN: 'x'.repeat(31) }), /TASK_TOKEN/);
});

test('what the bridge refuses comes back with its HTTP status', async (t) => {
  let status = 'invalid';
  const { c, send } = await api(t, {
    bridgeOptions: { ops: { task_get: () => ({ ok: false, status, content: 'no' }) } },
  });
  for (const [kind, expected] of [
    ['invalid', 400],
    ['not_found', 404],
    ['refused', 409],
    ['unknown', 503],
  ]) {
    status = kind;
    const answer = await send('GET', `/tasks/${TASK.id}`);
    assert.equal(answer.status, expected, kind);
    assert.equal(typeof (await answer.json()).error, 'string');
  }
  await c.fake.stop();
  await c.bridge.close();
  assert.equal((await send('GET', `/tasks/${TASK.id}`)).status, 503);
});

test('half a character is refused, not sent on to drop the bridge line', async (t) => {
  const { c, send } = await api(t);
  const refused = await send('POST', '/tasks', { body: { ...NEW_TASK, title: 'x\ud800' } });
  assert.equal(refused.status, 400);
  assert.match((await refused.json()).error, /lone surrogate/);
  assert.equal(c.fake.calls.length, 0);
});

test('a body over 128kb does not reach the bridge', async (t) => {
  const { c, send } = await api(t);
  const big = { ...NEW_TASK, instructions: 'x'.repeat(129 * 1024) };
  assert.equal((await send('POST', '/tasks', { body: big })).status, 413);
  assert.equal(c.fake.calls.length, 0);
});
