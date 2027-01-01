// Origin: cosmo:cosmo-connector/test/auth.test.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import test from 'node:test';
import { covers, createAuth } from '../src/auth.mjs';
import { CLAUDE_CALLBACK } from '../src/config.mjs';
import { hashPassword } from '../src/secrets.mjs';
import { fakeBridge, PASSWORD, startConnector, testConfig } from './helpers.mjs';

test('an unsigned call is refused and points at the sign-in metadata', async (t) => {
  const c = await startConnector(t);
  const refused = await c.rpc('nonsense', 'tools/list');
  assert.equal(refused.status, 401);
  assert.match(
    refused.headers.get('www-authenticate'),
    /resource_metadata="http:\/\/127\.0\.0\.1:8790\/\.well-known\/oauth-protected-resource\/mcp"/,
  );
  const resource = await (await fetch(`${c.base}/.well-known/oauth-protected-resource/mcp`)).json();
  assert.equal(resource.resource, c.config.mcpUrl);
  const server = await (await fetch(`${c.base}/.well-known/oauth-authorization-server`)).json();
  assert.deepEqual(server.code_challenge_methods_supported, ['S256']);
});

test('nothing can register itself, and another client id gets no sign-in page', async (t) => {
  const c = await startConnector(t);
  const registered = await fetch(`${c.base}/register`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ redirect_uris: [CLAUDE_CALLBACK] }),
  });
  assert.equal(registered.status, 404);
  const metadata = await (await fetch(`${c.base}/.well-known/oauth-authorization-server`)).json();
  assert.equal(metadata.registration_endpoint, undefined);
  const { response, requestId } = await c.startSignIn('someone-else');
  assert.equal(response.status, 400);
  assert.equal(requestId, undefined);
});

test('password plus authenticator code signs in, and the token reaches the tools', async (t) => {
  const c = await startConnector(t);
  const { tokens } = await c.signIn();
  assert.ok(tokens.access_token);
  const listed = await c.rpc(tokens.access_token, 'tools/list');
  assert.equal(listed.status, 200);
  assert.ok(listed.body.result.tools.length > 0);
});

test('a wrong password, a reused code and a wrong verifier are all refused', async (t) => {
  const c = await startConnector(t);
  const { client } = c;

  const first = await c.startSignIn(client.client_id);
  const wrong = await c.consent(first.requestId, { password: 'guess' });
  assert.equal(wrong.status, 200);
  assert.match(await wrong.text(), /was wrong/);

  const used = c.code();
  const approved = await c.consent(first.requestId, { totp: used });
  assert.equal(approved.status, 302);
  const authCode = new URL(approved.headers.get('location')).searchParams.get('code');

  const second = await c.startSignIn(client.client_id);
  const replay = await c.consent(second.requestId, { totp: used });
  assert.equal(replay.status, 200);

  const exchange = {
    grant_type: 'authorization_code',
    client_id: client.client_id,
    code: authCode,
    redirect_uri: CLAUDE_CALLBACK,
  };
  const badVerifier = await c.token({ ...exchange, code_verifier: 'x'.repeat(43) });
  assert.equal(badVerifier.status, 400);
  assert.equal(
    (await c.token({ ...exchange, code_verifier: first.verifier })).status,
    400,
    'a failed try spends the code',
  );
});

test('a code exchanges once', async (t) => {
  const c = await startConnector(t);
  const { client } = c;
  const { requestId, verifier } = await c.startSignIn(client.client_id);
  const approved = await c.consent(requestId);
  const exchange = {
    grant_type: 'authorization_code',
    client_id: client.client_id,
    code: new URL(approved.headers.get('location')).searchParams.get('code'),
    code_verifier: verifier,
    redirect_uri: CLAUDE_CALLBACK,
  };
  assert.equal((await c.token(exchange)).status, 200);
  assert.equal((await c.token(exchange)).status, 400);
});

test('one address being locked out does not lock out another', async (t) => {
  const c = await startConnector(t);
  const { client } = c;
  const { requestId } = await c.startSignIn(client.client_id);
  const from = (ip, password) =>
    fetch(`${c.base}/consent`, {
      method: 'POST',
      redirect: 'manual',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': ip },
      body: new URLSearchParams({ request_id: requestId, password, totp: c.code(), action: 'approve' }).toString(),
    });
  for (let i = 0; i < 40; i += 1) await from('2001:db8::7', 'guess');
  assert.equal((await from('2001:db8::7', PASSWORD)).status, 429);
  assert.equal((await from('2001:db8::9', PASSWORD)).status, 302);
});

test('tokens are only issued for the MCP address, and only to Claude', async () => {
  const config = testConfig();
  const { provider } = createAuth(config, { log: () => {} });
  const res = { status: () => res, set: () => res, send: () => res };
  const who = provider.clientsStore.getClient(config.clientId);
  await assert.rejects(
    provider.authorize(who, { redirectUri: 'https://evil.example.com/cb', codeChallenge: 'c' }, res),
    /redirect_uri not allowed/,
  );
  await assert.rejects(
    provider.authorize(
      who,
      { redirectUri: CLAUDE_CALLBACK, codeChallenge: 'c', resource: new URL(config.origin) },
      res,
    ),
    /wrong resource/,
  );
});

test('a new password ends sessions, and sessions survive a restart', async (t) => {
  const c = await startConnector(t);
  const { tokens } = await c.signIn();
  await createAuth(c.config, { log: () => {} }).provider.verifyAccessToken(tokens.access_token);
  const changed = createAuth({ ...c.config, passwordHash: hashPassword('a different password') }, { log: () => {} });
  await assert.rejects(changed.provider.verifyAccessToken(tokens.access_token), /sign-in required/);
});

test('a damaged state file stops the start', () => {
  const config = testConfig();
  fs.mkdirSync(config.stateDir, { recursive: true });
  for (const bad of [
    'null',
    '[]',
    '{"access": 3}',
    '{"lastTotpStep": "9"}',
    '{"access": {"k": 1}}',
    '{"used": {"k": {}}}',
    '{',
  ]) {
    fs.writeFileSync(path.join(config.stateDir, 'oauth-state.json'), bad);
    assert.throws(() => createAuth(config), /state file|cannot read/, bad);
  }
});

test('five wrong tries lock the address out, even with the right password', async (t) => {
  const c = await startConnector(t);
  const { client } = c;
  const { requestId } = await c.startSignIn(client.client_id);
  for (let i = 0; i < 5; i += 1) await c.consent(requestId, { password: 'guess' });
  assert.equal((await c.consent(requestId)).status, 429);
});

test('deny sends Claude an access_denied error', async (t) => {
  const c = await startConnector(t);
  const { client } = c;
  const { requestId } = await c.startSignIn(client.client_id);
  const denied = await c.consent(requestId, { action: 'deny' });
  assert.equal(new URL(denied.headers.get('location')).searchParams.get('error'), 'access_denied');
});

test('refresh tokens rotate, and using one twice ends the session', async (t) => {
  const c = await startConnector(t);
  const { client, tokens } = await c.signIn();
  const refresh = (value) =>
    c.token({ grant_type: 'refresh_token', client_id: client.client_id, refresh_token: value });

  const next = await (await refresh(tokens.refresh_token)).json();
  assert.notEqual(next.refresh_token, tokens.refresh_token);
  assert.equal((await c.rpc(next.access_token, 'tools/list')).status, 200);

  assert.equal((await refresh(tokens.refresh_token)).status, 400);
  assert.equal((await c.rpc(next.access_token, 'tools/list')).status, 401);
  assert.equal((await refresh(next.refresh_token)).status, 400);
});

test('access tokens expire', async (t) => {
  let time = Date.now();
  const c = await startConnector(t, { clock: () => time });
  const { tokens } = await c.signIn();
  time += 2 * 3600 * 1000;
  assert.equal((await c.rpc(tokens.access_token, 'tools/list')).status, 401);
});

test('guessing the authenticator code from many addresses is capped', async (t) => {
  const c = await startConnector(t);
  const { client } = c;
  const { requestId } = await c.startSignIn(client.client_id);
  const from = (ip, totp) =>
    fetch(`${c.base}/consent`, {
      method: 'POST',
      redirect: 'manual',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': ip },
      body: new URLSearchParams({ request_id: requestId, password: PASSWORD, totp, action: 'approve' }).toString(),
    });
  for (let i = 0; i < 10; i += 1) assert.equal((await from(`2001:db8::1:${i}`, 'nope')).status, 200);
  assert.equal((await from('2001:db8::9', c.code())).status, 429);
});

const withHost = (base, host) =>
  new Promise((resolve, reject) => {
    http
      .get(`${base}/health`, { headers: { host } }, (res) => {
        res.resume();
        resolve(res.statusCode);
      })
      .on('error', reject);
  });

test('requests under another name are turned away', async (t) => {
  const c = await startConnector(t);
  assert.equal(await withHost(c.base, 'rebind.attacker.example'), 421);
  assert.equal(await withHost(c.base, '127.0.0.1.attacker.example'), 421);
  assert.equal(await withHost(c.base, 'localhost:8790'), 200);
});

test('a runaway caller is slowed down', async (t) => {
  const c = await startConnector(t);
  const { tokens } = await c.signIn();
  for (let i = 0; i < 600; i += 1) assert.equal((await c.rpc(tokens.access_token, 'tools/list')).status, 200);
  assert.equal((await c.rpc(tokens.access_token, 'tools/list')).status, 429);
});

test('the token endpoint needs the client secret', async (t) => {
  const c = await startConnector(t);
  const { requestId, verifier } = await c.startSignIn(c.client.client_id);
  const approved = await c.consent(requestId);
  const exchange = {
    grant_type: 'authorization_code',
    client_id: c.client.client_id,
    code: new URL(approved.headers.get('location')).searchParams.get('code'),
    code_verifier: verifier,
    redirect_uri: CLAUDE_CALLBACK,
  };
  assert.equal((await c.token({ ...exchange, client_secret: 'wrong' })).status, 400);
  assert.equal((await c.token(exchange)).status, 200);
});

test('a flood of sign-in pages cannot push the owner out, and a forged form is refused', async (t) => {
  const c = await startConnector(t);
  const mine = await c.startSignIn(c.client.client_id);
  for (let i = 0; i < 30; i += 1) await c.startSignIn(c.client.client_id);
  const [body] = mine.requestId.split('.');
  assert.equal((await c.consent(`${body}.forged`)).status, 400);
  assert.equal((await c.consent(mine.requestId)).status, 302);
});

test('many wrong addresses do not free a locked one', async (t) => {
  const c = await startConnector(t, { maxAddresses: 10 });
  const { requestId } = await c.startSignIn(c.client.client_id);
  const from = (ip, password) =>
    fetch(`${c.base}/consent`, {
      method: 'POST',
      redirect: 'manual',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': ip },
      body: new URLSearchParams({ request_id: requestId, password, totp: 'nope', action: 'approve' }).toString(),
    });
  for (let i = 0; i < 5; i += 1) await from('2001:db8::7', 'guess');
  for (let i = 0; i < 25; i += 1) await from(`2001:db8:1::${i}`, 'guess');
  assert.equal((await from('2001:db8::7', PASSWORD)).status, 429);
});

test('parallel guesses cannot slip past the lock', async (t) => {
  const c = await startConnector(t);
  const { requestId } = await c.startSignIn(c.client.client_id);
  const answers = await Promise.all(Array.from({ length: 12 }, () => c.consent(requestId, { password: 'guess' })));
  assert.equal(answers.filter((a) => a.status === 200).length, 5);
  assert.equal(answers.filter((a) => a.status === 429).length, 7);
});

test('a parallel burst with a leaked password stays under the shared cap', async (t) => {
  const c = await startConnector(t);
  const { requestId } = await c.startSignIn(c.client.client_id);
  const from = (i) =>
    fetch(`${c.base}/consent`, {
      method: 'POST',
      redirect: 'manual',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': `2001:db8::2:${i}` },
      body: new URLSearchParams({
        request_id: requestId,
        password: PASSWORD,
        totp: 'nope',
        action: 'approve',
      }).toString(),
    });
  const answers = await Promise.all(Array.from({ length: 30 }, (_, i) => from(i)));
  assert.equal(answers.filter((a) => a.status === 200).length, 10);
});

test('a replay long after the spent token expired still ends the session', async (t) => {
  let time = Date.now();
  const c = await startConnector(t, { clock: () => time });
  const { tokens } = await c.signIn();
  const refresh = (value) =>
    c.token({ grant_type: 'refresh_token', client_id: c.client.client_id, refresh_token: value });
  let current = tokens;
  for (let i = 0; i < 3; i += 1) {
    time += 20 * 24 * 3600 * 1000;
    current = await (await refresh(current.refresh_token)).json();
  }
  assert.equal((await refresh(tokens.refresh_token)).status, 400);
  assert.equal((await refresh(current.refresh_token)).status, 400, 'the whole session ended');
});

test('a bridge that allows more than a sign-in was shown needs a new one', async (t) => {
  const c = await startConnector(t, { bridgeOptions: { access: 'read' } });
  const { client, tokens } = await c.signIn();
  assert.equal((await c.rpc(tokens.access_token, 'tools/list')).status, 200);

  // The owner installs again with more access; the bridge comes back with it.
  await c.fake.stop();
  await fakeBridge(t, c.config.bridgeSocket, { access: 'work' });
  while (c.bridge.access() !== 'work') await new Promise((resolve) => setTimeout(resolve, 20));

  assert.equal((await c.rpc(tokens.access_token, 'tools/list')).status, 401);
  const refreshed = await c.token({
    grant_type: 'refresh_token',
    client_id: client.client_id,
    refresh_token: tokens.refresh_token,
  });
  assert.equal((await refreshed.json()).error, 'invalid_grant');
  const again = await c.signIn(1);
  assert.equal((await c.rpc(again.tokens.access_token, 'tools/list')).status, 200);
});

test('a call is checked against the sign-in as it is sent', () => {
  assert.equal(covers('work', 'read'), true);
  assert.equal(covers('read', 'read'), true);
  assert.equal(covers('read', 'work'), false);
  assert.equal(covers(undefined, 'edit'), false);
  assert.equal(covers('work', 'unheard-of'), false);
});
