// Origin: wanda
import assert from 'node:assert/strict';
import test from 'node:test';
import { annotations, MAX_TEXT, render } from '../src/tools.mjs';
import { DECLARED, startConnector } from './helpers.mjs';

async function session(t, bridgeOptions) {
  const c = await startConnector(t, { bridgeOptions });
  const { tokens } = await c.signIn();
  const list = async () => (await c.rpc(tokens.access_token, 'tools/list')).body.result.tools;
  const call = async (name, args, options) => {
    const { body } = await c.rpc(tokens.access_token, 'tools/call', { name, arguments: args }, options);
    return { isError: Boolean(body.result.isError), text: body.result.content[0].text };
  };
  return { c, tokens, list, call };
}

test('the tools are what the bridge declares, with hints by effect, and the status', async (t) => {
  const s = await session(t);
  const tools = await s.list();
  assert.deepEqual(
    tools.map((tool) => tool.name),
    ['wanda_status', ...DECLARED.map((tool) => tool.name)],
  );
  const by = Object.fromEntries(tools.map((tool) => [tool.name, tool]));
  assert.equal(by.read.annotations.readOnlyHint, true);
  assert.equal(by.write.annotations.destructiveHint, true);
  assert.equal(by.shell.annotations.openWorldHint, true);
  assert.deepEqual(by.read.inputSchema, DECLARED[0].parameters);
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

test('a request that is given up cancels its call', async (t) => {
  const s = await session(t, { answer: () => undefined });
  const gone = new AbortController();
  const request = s.call('shell', {}, { signal: gone.signal }).catch((error) => error.name);
  for (let i = 0; i < 500 && s.c.fake.calls.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));
  gone.abort();
  assert.equal(await request, 'AbortError');
  for (let i = 0; i < 500 && s.c.fake.calls.length < 2; i += 1) await new Promise((r) => setTimeout(r, 10));
  assert.equal(s.c.fake.calls[1]?.op, 'cancel');
});

test('a cancel sent as its own request ends the call that it names', async (t) => {
  const s = await session(t, { answer: () => undefined });
  const request = s.call('shell', {});
  for (let i = 0; i < 500 && s.c.fake.calls.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));
  await fetch(`${s.c.base}/mcp`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${s.tokens.access_token}`,
      'content-type': 'application/json',
      accept: 'application/json, text/event-stream',
    },
    body: JSON.stringify({ jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 1 } }),
  });
  const answer = await request;
  assert.match(answer.text, /may_have_had_effects/);
  assert.equal(s.c.fake.calls[1].op, 'cancel');
});

test('arguments with half a character are refused here, not sent on', async (t) => {
  const s = await session(t);
  const refused = await s.call('write', { path: 'a', content: 'x\ud83d' });
  assert.equal(refused.isError, true);
  assert.match(refused.text, /lone surrogate/);
  assert.equal((await s.call('write', { path: 'a', 'k\udc00': 1 })).isError, true);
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
