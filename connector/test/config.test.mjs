// Origin: wanda
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { loadConfig } from '../src/config.mjs';
import { tempDir, testConfig } from './helpers.mjs';

const setup = path.join(import.meta.dirname, '../bin/setup.mjs');

test('setup writes secrets only its owner reads, which the front then accepts', () => {
  const file = path.join(tempDir(), 'front.env');
  const shown = execFileSync(process.execPath, [setup, 'https://wanda.example.com', file], { encoding: 'utf8' });
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  const env = Object.fromEntries(
    fs
      .readFileSync(file, 'utf8')
      .trim()
      .split('\n')
      .map((line) => [line.slice(0, line.indexOf('=')), line.slice(line.indexOf('=') + 1)]),
  );
  const config = loadConfig(env);
  assert.equal(config.mcpUrl, 'https://wanda.example.com/mcp');
  assert.equal(config.bridgeSocket, '/run/wanda-bridge/bridge.sock');
  assert.match(shown, new RegExp(config.clientSecret));
  assert.ok(!fs.readFileSync(file, 'utf8').includes(/Owner password:\s+(\S+)/.exec(shown)[1]));
  assert.throws(() => execFileSync(process.execPath, [setup, 'https://wanda.example.com', file], { stdio: 'pipe' }));
});

test('a setting that cannot be trusted stops the start', () => {
  const good = testConfig();
  const env = {
    PUBLIC_URL: 'https://wanda.example.com',
    OWNER_PASSWORD_HASH: good.passwordHash,
    TOTP_SECRET: good.totpSecret,
    OAUTH_CLIENT_ID: good.clientId,
    OAUTH_CLIENT_SECRET: good.clientSecret,
  };
  assert.equal(loadConfig(env).port, 8790);
  const bad = {
    PUBLIC_URL: 'http://wanda.example.com',
    OWNER_PASSWORD_HASH: 'plain',
    TOTP_SECRET: 'abc',
    OAUTH_CLIENT_SECRET: 'short',
    PORT: '0',
    WANDA_BRIDGE_SOCKET: 'relative.sock',
    ACCESS_TOKEN_TTL_SECONDS: '1',
  };
  for (const [name, value] of Object.entries(bad)) {
    assert.throws(() => loadConfig({ ...env, [name]: value }), name);
  }
  assert.throws(() => loadConfig({}), /PUBLIC_URL/);
  // An access token may not outlive the refresh token by which its session is remembered.
  const longer = { ...env, ACCESS_TOKEN_TTL_SECONDS: '7200', REFRESH_TOKEN_TTL_SECONDS: '3600' };
  assert.throws(() => loadConfig(longer), /may not be longer/);
});
