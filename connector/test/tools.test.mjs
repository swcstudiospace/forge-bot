// Origin: wanda
import assert from 'node:assert/strict';
import test from 'node:test';
import { annotations, MAX_TEXT, render } from '../src/tools.mjs';
import { DECLARED, startConnector, TASK, until } from './helpers.mjs';

async function session(t, bridgeOptions) {
  const c = await startConnector(t, { bridgeOptions });
  const { tokens } = await c.signIn();
  const list = async () => (await c.rpc(tokens.access_token, 'tools/list')).body.result.tools;
  const call = async (name, args, options) => {
    const { body } = await c.rpc(tokens.access_token, 'tools/call', { name, arguments: args }, options);
    return { isError: Boolean(body.result.isError), text: body.result.content[0].text };
  };
  const notify = (method, params) =>
    fetch(`${c.base}/mcp`, {
      method: 'POST',
      headers: {
        authorization: `Bearer ${tokens.access_token}`,
        'content-type': 'application/json',
        accept: 'application/json, text/event-stream',
      },
      body: JSON.stringify({ jsonrpc: '2.0', method, params }),
    });
  return { c, tokens, list, call, notify };
}

test('the tools are what the bridge declares, with hints by effect, and the status', async (t) => {
  const s = await session(t);
  const tools = await s.list();
  assert.deepEqual(tools.map((tool) => tool.name).sort(), [
    'read',
    'shell',
    'wanda_status',
    'wanda_task_report',
    'wanda_task_take',
    'wanda_tasks',
    'write',
  ]);
  const by = Object.fromEntries(tools.map((tool) => [tool.name, tool]));
  assert.equal(by.read.annotations.readOnlyHint, true);
  assert.equal(by.write.annotations.destructiveHint, true);
  assert.equal(by.shell.annotations.openWorldHint, true);
  const { properties, required } = by.read.inputSchema;
  assert.deepEqual(properties.path, DECLARED[0].parameters.properties.path);
  assert.deepEqual([properties.call_id.type, properties.task.type], ['string', 'string']);
  assert.deepEqual(required, ['path']);
});

test('a call goes to the bridge, and its result comes back as text', async (t) => {
  const s = await session(t, {
    answer: (message) =>
      message.name === 'read'
        ? { ok: true, status: 'ok', content: { tag: 'ab', content: '1:one\n2:two\n' } }
        : { ok: false, status: 'not_executed', why: 'denied', content: null },
  });
  const read = await s.call('read', { path: 'a' });
  assert.deepEqual(read, { isError: false, text: '{"tag":"ab"}\n--- content ---\n1:one\n2:two\n' });
  assert.deepEqual(s.c.fake.calls[0].args, { path: 'a' });
  const denied = await s.call('shell', {});
  assert.deepEqual(denied, { isError: true, text: '[not_executed: denied]' });
  const status = await s.call('wanda_status', {});
  assert.match(status.text, /bridge-1/);
});

test('call_id and task go to the bridge beside the arguments, not among them', async (t) => {
  const s = await session(t);
  await s.call('read', { path: 'a', call_id: 'k-1', task: TASK.id });
  await s.call('read', { path: 'b' });
  const [first, second] = s.c.fake.calls;
  assert.deepEqual([first.args, first.call_id, first.task], [{ path: 'a' }, 'k-1', TASK.id]);
  assert.deepEqual(second.args, { path: 'b' });
  assert.equal(second.call_id ?? null, null);
  assert.equal(second.task ?? null, null);
});

test('a request that is given up cancels its call', async (t) => {
  const s = await session(t, { answer: () => undefined });
  const gone = new AbortController();
  const request = s.call('shell', {}, { signal: gone.signal }).catch((error) => error.name);
  await until(() => s.c.fake.calls.length === 1);
  gone.abort();
  assert.equal(await request, 'AbortError');
  await until(() => s.c.fake.calls.length === 2);
  assert.equal(s.c.fake.calls[1].op, 'cancel');
});

test('a request with a call_id that is given up leaves its call running', async (t) => {
  const s = await session(t, { answer: () => undefined });
  const gone = new AbortController();
  const request = s.call('shell', { call_id: 'k-1' }, { signal: gone.signal }).catch((error) => error.name);
  await until(() => s.c.fake.calls.length === 1);
  gone.abort();
  assert.equal(await request, 'AbortError');
  // Time for the server to see the connection close, then a round trip past it.
  await new Promise((resolve) => setTimeout(resolve, 200));
  await s.call('wanda_status', {});
  assert.deepEqual(
    s.c.fake.calls.map((message) => message.op),
    ['call', 'status'],
  );
  // It can still be cancelled by name after the connection is gone.
  await s.notify('notifications/cancelled', { requestId: 1 });
  await until(() => s.c.fake.calls.length === 3);
  assert.equal(s.c.fake.calls[2].op, 'cancel');
  assert.equal(s.c.fake.calls[2].target, s.c.fake.calls[0].id);
});

for (const [kind, args] of [
  ['without', {}],
  ['with', { call_id: 'k-1' }],
]) {
  test(`a cancel sent as its own request ends the call that it names, ${kind} a call_id`, async (t) => {
    const s = await session(t, { answer: () => undefined });
    const request = s.call('shell', args);
    await until(() => s.c.fake.calls.length === 1);
    await s.notify('notifications/cancelled', { requestId: 1 });
    const answer = await request;
    assert.match(answer.text, /may_have_had_effects/);
    assert.equal(s.c.fake.calls[1].op, 'cancel');
    assert.equal(s.c.fake.calls[1].target, s.c.fake.calls[0].id);
  });
}

test('a cancel ends the call still waited for, not one with its id that lost its caller', async (t) => {
  const s = await session(t, { answer: () => undefined });
  const gone = new AbortController();
  const lost = s.call('shell', { call_id: 'k-1' }, { signal: gone.signal }).catch((error) => error.name);
  await until(() => s.c.fake.calls.length === 1);
  gone.abort();
  assert.equal(await lost, 'AbortError');
  await new Promise((resolve) => setTimeout(resolve, 200));
  // A later client numbers its requests from the start again.
  const waited = s.call('shell', { call_id: 'k-2' });
  await until(() => s.c.fake.calls.length === 2);
  await s.notify('notifications/cancelled', { requestId: 1 });
  assert.match((await waited).text, /may_have_had_effects/);
  assert.equal(s.c.fake.calls[2].op, 'cancel');
  assert.equal(s.c.fake.calls[2].target, s.c.fake.calls[1].id);
});

test('the task tools list, take and report through the bridge, at any access', async (t) => {
  const s = await session(t, { access: 'read' });
  const listed = await s.call('wanda_tasks', {});
  assert.equal(listed.isError, false);
  assert.match(listed.text, new RegExp(TASK.id));
  const taken = await s.call('wanda_task_take', { task: TASK.id });
  assert.equal(taken.isError, false);
  assert.match(taken.text, /first line\nsecond line/);
  const reported = await s.call('wanda_task_report', { task: TASK.id, status: 'done', report: 'it builds' });
  assert.equal(reported.isError, false);
  assert.deepEqual(
    s.c.fake.calls.map(({ id, ...message }) => message),
    [
      { op: 'task_list' },
      { op: 'task_take', task: TASK.id },
      { op: 'task_report', task: TASK.id, status: 'done', report: 'it builds' },
    ],
  );
});

test('a task that the bridge refuses is an error with its reason', async (t) => {
  const s = await session(t, {
    ops: { task_take: () => ({ ok: false, status: 'refused', content: 'the task is finished' }) },
  });
  const refused = await s.call('wanda_task_take', { task: TASK.id });
  assert.equal(refused.isError, true);
  assert.match(refused.text, /the task is finished/);
});

test('arguments with half a character are refused here, not sent on', async (t) => {
  const s = await session(t);
  const refused = await s.call('write', { path: 'a', content: 'x\ud83d' });
  assert.equal(refused.isError, true);
  assert.match(refused.text, /lone surrogate/);
  assert.equal((await s.call('write', { path: 'a', 'k\udc00': 1 })).isError, true);
  const report = { task: TASK.id, status: 'done', report: '\ud83d' };
  assert.equal((await s.call('wanda_task_report', report)).isError, true);
  assert.equal(s.c.fake.calls.length, 0);
  assert.equal((await s.call('write', { path: 'a', content: '\u{1F600}' })).isError, false);
});

test('the sign-in page says what approving allows', async (t) => {
  const reads = await startConnector(t, { bridgeOptions: { access: 'read' } });
  assert.match((await reads.startSignIn(reads.client.client_id)).html, /without changing them/);
  const works = await startConnector(t, { bridgeOptions: { access: 'work' } });
  assert.match(
    (await works.startSignIn(works.client.client_id)).html,
    /run commands there, without Wanda asking first/,
  );
});

test('text is rendered for a model, and cut at its limit', () => {
  assert.equal(render({ ok: true, content: 'plain' }), 'plain');
  assert.equal(render({ ok: true, content: [1, 2] }), '[1,2]');
  assert.equal(
    render({ ok: false, status: 'unknown', content: null, notice: 'New session.' }),
    'New session.\n[unknown]',
  );
  assert.ok(render({ ok: true, content: 'x'.repeat(MAX_TEXT + 1) }).endsWith('characters]'));
  // A cut through the middle of a character leaves no half of it.
  assert.ok(render({ ok: true, content: `${'x'.repeat(MAX_TEXT - 1)}\u{1F600}` }).isWellFormed());
  assert.deepEqual(annotations('write').openWorldHint, false);
});
