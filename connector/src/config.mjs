// Origin: cosmo:cosmo-connector/src/config.mjs
// Settings of the front, read from the environment (systemd loads them from a root-only file).
// What the tools may reach is the bridge's setting, not one of these.
import os from 'node:os';
import path from 'node:path';

export const CLAUDE_CALLBACK = 'https://claude.ai/api/mcp/auth_callback';
const LOOPBACK = new Set(['127.0.0.1', 'localhost']);

const expandHome = (p) => path.resolve(p.replace(/^~(?=$|\/)/, os.homedir()));

function required(env, name) {
  if (!env[name]) throw new Error(`Missing required setting ${name}. See deploy/front.env.example.`);
  return env[name];
}

function whole(env, name, fallback, min, max) {
  const value = Number(env[name] || fallback);
  if (!Number.isInteger(value) || value < min || value > max) {
    throw new Error(`${name} must be a whole number from ${min} to ${max}`);
  }
  return value;
}

function originOnly(value, name) {
  const url = new URL(value);
  if (url.pathname !== '/' || url.search || url.hash || url.username || url.password) {
    throw new Error(`${name} must be an origin only, like https://wanda.example.com`);
  }
  return url;
}

export function loadConfig(env = process.env) {
  const publicUrl = originOnly(required(env, 'PUBLIC_URL'), 'PUBLIC_URL');
  const testing = env.ALLOW_HTTP_FOR_TESTING === '1' && LOOPBACK.has(publicUrl.hostname);
  if (publicUrl.protocol !== 'https:' && !testing) {
    throw new Error('PUBLIC_URL must use https://');
  }

  // A malformed secret should stop the service, not fail at sign-in.
  const passwordHash = required(env, 'OWNER_PASSWORD_HASH');
  if (!/^scrypt:[A-Za-z0-9_-]{16,}:[A-Za-z0-9_-]{40,}$/.test(passwordHash)) {
    throw new Error('OWNER_PASSWORD_HASH is not a hash made by bin/setup.mjs');
  }
  const totpSecret = required(env, 'TOTP_SECRET');
  if (!/^[A-Z2-7]{16,}$/.test(totpSecret)) {
    throw new Error('TOTP_SECRET must be a base32 secret of at least 16 characters');
  }

  const clientId = required(env, 'OAUTH_CLIENT_ID');
  const clientSecret = required(env, 'OAUTH_CLIENT_SECRET');
  if (clientSecret.length < 32) throw new Error('OAUTH_CLIENT_SECRET must be at least 32 characters');

  // Without a token there is no task API.
  const taskToken = env.TASK_TOKEN || null;
  if (taskToken && taskToken.length < 32) throw new Error('TASK_TOKEN must be at least 32 characters');

  const bridgeSocket = env.WANDA_BRIDGE_SOCKET || '/run/wanda-bridge/bridge.sock';
  if (!path.isAbsolute(bridgeSocket)) throw new Error('WANDA_BRIDGE_SOCKET must be an absolute path');

  const accessTokenTtl = whole(env, 'ACCESS_TOKEN_TTL_SECONDS', 3600, 60, 24 * 3600);
  const refreshTokenTtl = whole(env, 'REFRESH_TOKEN_TTL_SECONDS', 30 * 24 * 3600, 3600, 90 * 24 * 3600);
  // A session is remembered as long as its refresh token, which the access token may not outlive.
  if (accessTokenTtl > refreshTokenTtl) {
    throw new Error('ACCESS_TOKEN_TTL_SECONDS may not be longer than REFRESH_TOKEN_TTL_SECONDS');
  }

  return Object.freeze({
    clientId,
    clientSecret,
    origin: publicUrl.origin,
    mcpUrl: `${publicUrl.origin}/mcp`,
    port: whole(env, 'PORT', 8790, 1, 65535),
    stateDir: expandHome(env.STATE_DIR || '~/.local/state/wanda-connector'),
    passwordHash,
    totpSecret,
    taskToken,
    redirectUris: Object.freeze([CLAUDE_CALLBACK]),
    bridgeSocket,
    accessTokenTtl,
    refreshTokenTtl,
  });
}
