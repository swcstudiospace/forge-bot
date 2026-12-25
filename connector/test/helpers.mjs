// Origin: cosmo:cosmo-connector/test/helpers.mjs
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { createApp } from '../src/app.mjs';
import { createAuth } from '../src/auth.mjs';
import { createBridge, encodeFrame, frameReader } from '../src/bridge.mjs';
import { CLAUDE_CALLBACK, loadConfig } from '../src/config.mjs';
import { base32Encode, hashPassword, totpAt } from '../src/secrets.mjs';

export const PASSWORD = 'correct horse battery staple';
export const CLIENT_ID = 'wanda-test-client';
export const CLIENT_SECRET = 'test-client-secret-0123456789-abcdefgh';
export const TOTP_SECRET = base32Encode(Buffer.from('12345678901234567890'));
const PASSWORD_HASH = hashPassword(PASSWORD);

export const DECLARED = [
  {
    name: 'read',
    class: 'read',
    description: 'Shows a file.',
    parameters: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] },
  },
  { name: 'write', class: 'write', description: 'Writes.', parameters: { type: 'object', properties: {} } },
  { name: 'shell', class: 'execute', description: 'Runs.', parameters: { type: 'object', properties: {} } },
];

export function tempDir() {
  // Short, because a Unix socket's path is short.
  return fs.mkdtempSync(path.join(os.tmpdir(), 'wc-'));
}

export function testConfig(env = {}) {
  const dir = tempDir();
  return loadConfig({
    PUBLIC_URL: 'http://127.0.0.1:8790',
    ALLOW_HTTP_FOR_TESTING: '1',
    STATE_DIR: path.join(dir, 'state'),
    OWNER_PASSWORD_HASH: PASSWORD_HASH,
    TOTP_SECRET,
    OAUTH_CLIENT_ID: CLIENT_ID,
    OAUTH_CLIENT_SECRET: CLIENT_SECRET,
    WANDA_BRIDGE_SOCKET: path.join(dir, 'b.sock'),
    ...env,
  });
}

// A stand-in for the bridge on a real socket, which records what it was asked. `answer` gives the
// reply to a call, or undefined to leave it open.
export async function fakeBridge(t, socketPath, { access = 'work', tools = DECLARED, answer, version = 1 } = {}) {
  const calls = [];
  const lines = new Set();
  const server = net.createServer((line) => {
    lines.add(line);
    line.on('close', () => lines.delete(line));
    line.on('error', () => {});
    const send = (message) => line.write(encodeFrame(message));
    send({ type: 'ready', v: version, access, tools });
    line.on(
      'data',
      frameReader((message) => {
        calls.push(message);
        if (message.op === 'cancel') {
          send({ id: message.id, ok: true });
          send({ id: message.target, ok: false, status: 'may_have_had_effects', content: 'cancelled' });
          return;
        }
        if (message.op === 'status') {
          send({ id: message.id, ok: true, status: 'ok', content: { access, session: 'bridge-1' } });
          return;
        }
        const reply = answer ? answer(message) : { ok: true, status: 'ok', content: 'done' };
        if (reply) send({ id: message.id, ...reply });
      }),
    );
  });
  await new Promise((resolve) => server.listen(socketPath, resolve));
  const stop = async () => {
    for (const line of lines) line.destroy();
    if (server.listening) await new Promise((resolve) => server.close(resolve));
  };
  t.after(stop);
  return { calls, stop };
}

export async function startConnector(t, { clock, maxAddresses, bridgeOptions } = {}) {
  const config = testConfig();
  const fake = await fakeBridge(t, config.bridgeSocket, bridgeOptions);
  const logs = [];
  const now = clock ?? Date.now;
  const bridge = createBridge({
    socketPath: config.bridgeSocket,
    log: (line) => logs.push(line),
    readyTimeoutMs: 1000,
  });
  bridge.start();
  await bridge.ready();
  const auth = createAuth(config, { now, log: (line) => logs.push(line), maxAddresses, access: bridge.access });
  const app = createApp(config, { bridge, auth, log: (...line) => logs.push(line.join(' ')) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  t.after(async () => {
    bridge.close();
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  });
  const base = `http://127.0.0.1:${server.address().port}`;
  const form = (fields) => ({
    method: 'POST',
    redirect: 'manual',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(fields).toString(),
  });

  async function startSignIn(clientId) {
    const verifier = crypto.randomBytes(32).toString('base64url');
    const challenge = crypto.createHash('sha256').update(verifier).digest('base64url');
    const query = new URLSearchParams({
      response_type: 'code',
      client_id: clientId,
      redirect_uri: CLAUDE_CALLBACK,
      code_challenge: challenge,
      code_challenge_method: 'S256',
      state: 'xyz',
      resource: config.mcpUrl,
    });
    const response = await fetch(`${base}/authorize?${query}`, { redirect: 'manual' });
    const html = await response.text();
    const requestId = /name="request_id" value="([^"]+)"/.exec(html)?.[1];
    return { response, html, requestId, verifier };
  }

  const code = (offset = 0) => totpAt(TOTP_SECRET, Math.floor(now() / 30_000) + offset);

  const consent = (requestId, { password = PASSWORD, totp = code(), action = 'approve' } = {}) =>
    fetch(`${base}/consent`, form({ request_id: requestId, password, totp, action }));

  const client = { client_id: CLIENT_ID, client_secret: CLIENT_SECRET };
  const token = (fields) => fetch(`${base}/token`, form({ client_secret: CLIENT_SECRET, ...fields }));

  async function signIn(offset = 0) {
    const { requestId, verifier } = await startSignIn(client.client_id);
    const approved = await consent(requestId, { totp: code(offset) });
    const authCode = new URL(approved.headers.get('location')).searchParams.get('code');
    const tokens = await (
      await token({
        grant_type: 'authorization_code',
        client_id: client.client_id,
        code: authCode,
        code_verifier: verifier,
        redirect_uri: CLAUDE_CALLBACK,
      })
    ).json();
    return { client, tokens };
  }

  async function rpc(accessToken, method, params = {}, { signal } = {}) {
    const response = await fetch(`${base}/mcp`, {
      method: 'POST',
      signal,
      headers: {
        authorization: `Bearer ${accessToken}`,
        'content-type': 'application/json',
        accept: 'application/json, text/event-stream',
      },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
    });
    return { status: response.status, headers: response.headers, body: await response.json() };
  }

  return { config, fake, bridge, logs, base, client, startSignIn, consent, token, signIn, rpc, code };
}
