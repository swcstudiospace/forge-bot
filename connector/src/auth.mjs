// Origin: cosmo:cosmo-connector/src/auth.mjs
// A single-owner OAuth 2.1 authorization server. The protocol work (PKCE, token
// and revocation endpoints, rate limits) is the MCP SDK's; this file supplies
// storage and the owner's sign-in page (password plus authenticator code).
//
// There is one client, made by bin/setup.mjs and typed into Claude by the owner.
// Nothing can register itself, so a sign-in someone else starts cannot be
// finished without the client secret.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import {
  InvalidGrantError,
  InvalidRequestError,
  InvalidTargetError,
  InvalidTokenError,
} from '@modelcontextprotocol/sdk/server/auth/errors.js';
import express from 'express';
import { randomToken, sha256, verifyPassword, verifyTotp } from './secrets.mjs';

export const SCOPE = 'wanda';
const MAX_TRACKED_ADDRESSES = 1000;
const PENDING_TTL = 10 * 60_000;
const CODE_TTL = 5 * 60_000;

// From the least to the most that a bridge can allow.
const RANK = Object.freeze({ read: 0, edit: 1, work: 2 });

// Whether a sign-in that was shown `granted` still stands with the bridge at `current`. A sign-in
// shown nothing was shown the least; a level that is not known covers nothing.
export const covers = (granted, current) => RANK[current] <= RANK[granted ?? 'read'];

// What the sign-in page says that approving allows, by access.
const REACH = Object.freeze({
  read: 'read and search the files in its work tree without changing them',
  edit: 'read, search and change the files in its work tree',
  work: 'read and change the files in its work tree and run commands there, without Wanda asking first',
});

export const escapeHtml = (s) =>
  String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);

// Compares two secrets without the time telling how much of them matched.
export const sameSecret = (a, b) => crypto.timingSafeEqual(Buffer.from(sha256(a)), Buffer.from(sha256(b)));

// Wrong tries by address: five within a quarter of an hour lock it for the rest of that time.
export function addressLock(now, maxAddresses = MAX_TRACKED_ADDRESSES) {
  const failures = new Map(); // address -> times of wrong tries
  const recent = (times = []) => times.filter((at) => at > now() - 15 * 60_000);
  return {
    locked: (ip) => recent(failures.get(ip)).length >= 5,
    fail(ip) {
      failures.set(ip, [...recent(failures.get(ip)), now()]);
      if (failures.size <= maxAddresses) return;
      // Make room without ever forgetting an address that is locked out.
      for (const [address, times] of failures) {
        if (recent(times).length < 5 && address !== ip) failures.delete(address);
      }
    },
    // Takes back the newest try of an address.
    forgive: (ip) => failures.get(ip)?.pop(),
  };
}

// A small HTML page of the owner's, with no scripts and nothing from elsewhere. `body` is HTML:
// whatever in it came from outside must be escaped.
export function page(res, status, body, { formAction = "'self'", title = 'Wanda sign-in' } = {}) {
  res
    .status(status)
    .set({
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'no-store',
      'Referrer-Policy': 'no-referrer',
      'X-Frame-Options': 'DENY',
      'Content-Security-Policy': `default-src 'none'; style-src 'unsafe-inline'; form-action ${formAction}; frame-ancestors 'none'`,
    })
    .send(
      '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">' +
        `<title>${title}</title><style>body{font:16px system-ui,sans-serif;max-width:28rem;margin:3rem auto;padding:0 1rem}` +
        'input{display:block;width:100%;padding:.6rem;margin:.3rem 0 1rem;font-size:1rem;box-sizing:border-box}' +
        `button{padding:.6rem 1.2rem;font-size:1rem;margin-right:.5rem}</style></head><body>${body}</body></html>`,
    );
}

function loadState(file, passwordHash) {
  const empty = { owner: sha256(passwordHash), lastTotpStep: 0, access: {}, refresh: {}, used: {} };
  let saved;
  try {
    saved = JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (error) {
    if (error.code === 'ENOENT') return empty;
    throw new Error(`cannot read ${file}: ${error.message}`);
  }
  const isTable = (value) => typeof value === 'object' && value !== null && !Array.isArray(value);
  const state = isTable(saved) ? { ...empty, ...saved } : null;
  const isRecord = (record) =>
    isTable(record) && Number.isFinite(record.expiresAt) && typeof record.clientId === 'string';
  const sound =
    state &&
    Number.isInteger(state.lastTotpStep) &&
    ['access', 'refresh', 'used'].every((key) => isTable(state[key]) && Object.values(state[key]).every(isRecord));
  if (!sound) {
    throw new Error(`${file} is not a sign-in state file; move it away to start clean`);
  }
  // A new password ends every session signed in under the old one. Used
  // authenticator codes stay used.
  if (saved.owner !== empty.owner) return { ...empty, lastTotpStep: state.lastTotpStep };
  return state;
}

export function createAuth(config, options = {}) {
  const { now = Date.now, log = console.log, maxAddresses, access = () => null } = options;
  fs.mkdirSync(config.stateDir, { recursive: true, mode: 0o700 });
  const file = path.join(config.stateDir, 'oauth-state.json');
  const state = loadState(file, config.passwordHash);
  const codes = new Map();
  const addresses = addressLock(now, maxAddresses);
  // Signs the sign-in form, so the server keeps nothing until the owner approves
  // and a flood of /authorize calls cannot push the owner's own request out.
  const formKey = crypto.randomBytes(32);
  const client = Object.freeze({
    client_id: config.clientId,
    client_secret: config.clientSecret,
    redirect_uris: [...config.redirectUris],
    token_endpoint_auth_method: 'client_secret_post',
  });
  let codeFailures = []; // right password, wrong authenticator code

  function save() {
    for (const table of [state.access, state.refresh]) {
      for (const [key, record] of Object.entries(table)) if (record.expiresAt <= now()) delete table[key];
    }
    // A spent token is remembered for as long as its session lives, so a late
    // replay still ends the session.
    const alive = new Set(Object.values(state.refresh).map((record) => record.family));
    for (const [key, record] of Object.entries(state.used)) if (!alive.has(record.family)) delete state.used[key];
    // Flushed before the rename, so a crash cannot bring back a used code.
    const handle = fs.openSync(`${file}.tmp`, 'w', 0o600);
    try {
      fs.writeFileSync(handle, JSON.stringify(state));
      fs.fsyncSync(handle);
    } finally {
      fs.closeSync(handle);
    }
    fs.renameSync(`${file}.tmp`, file);
    const directory = fs.openSync(config.stateDir, 'r');
    try {
      fs.fsyncSync(directory);
    } finally {
      fs.closeSync(directory);
    }
  }

  const audit = (event, detail = '') => log(`[auth] ${new Date(now()).toISOString()} ${event} ${detail}`.trim());

  function sameResource(resource) {
    if (!resource) return true;
    return String(resource).replace(/\/$/, '') === config.mcpUrl;
  }

  function revokeFamily(family) {
    for (const table of [state.access, state.refresh]) {
      for (const [key, record] of Object.entries(table)) if (record.family === family) delete table[key];
    }
  }

  function issue(clientId, family, level) {
    const token = randomToken();
    const refresh = randomToken();
    const session = { clientId, family, level };
    state.access[sha256(token)] = { ...session, expiresAt: now() + config.accessTokenTtl * 1000 };
    state.refresh[sha256(refresh)] = { ...session, expiresAt: now() + config.refreshTokenTtl * 1000 };
    save();
    return {
      access_token: token,
      token_type: 'Bearer',
      expires_in: config.accessTokenTtl,
      refresh_token: refresh,
      scope: SCOPE,
    };
  }

  // Whether the bridge now allows more than a session was shown when it was approved. While the
  // bridge is down nothing can be run; each call is checked again when it is sent.
  const raised = (record) => access() !== null && !covers(record.level, access());

  const clientsStore = { getClient: (id) => (id === client.client_id ? client : undefined) };

  const mac = (body) => crypto.createHmac('sha256', formKey).update(body).digest('base64url');

  function seal(request) {
    const body = Buffer.from(JSON.stringify(request)).toString('base64url');
    return `${body}.${mac(body)}`;
  }

  function unseal(value) {
    const [body = '', tag = ''] = value.split('.');
    const expected = Buffer.from(mac(body));
    if (expected.length !== Buffer.byteLength(tag) || !crypto.timingSafeEqual(expected, Buffer.from(tag))) return null;
    const request = JSON.parse(Buffer.from(body, 'base64url').toString('utf8'));
    return request.expiresAt > now() ? request : null;
  }

  // ---------- sign-in page ----------
  function showForm(res, id, request, message = '') {
    const destination = new URL(request.redirectUri);
    // What is shown is what is granted: a bridge that allows more later needs a new sign-in.
    const reach = REACH[request.level];
    page(
      res,
      200,
      `<h1>Allow Claude to use Wanda?</h1><p>It will be able to ${reach}.</p>` +
        `<p>Approving sends the sign-in back to <b>${escapeHtml(destination.host)}</b>. Only approve if you just started this from Claude.</p>` +
        (message ? `<p role="alert" style="color:#b00"><b>${escapeHtml(message)}</b></p>` : '') +
        `<form method="post" action="/consent"><input type="hidden" name="request_id" value="${escapeHtml(id)}">` +
        '<label>Owner password<input type="password" name="password" autocomplete="current-password" required autofocus></label>' +
        '<label>Authenticator code<input name="totp" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}" required></label>' +
        '<button name="action" value="approve">Approve</button><button name="action" value="deny" formnovalidate>Deny</button></form>',
      { formAction: `'self' ${destination.origin}` },
    );
  }

  // A shared limit on every failure would let a stranger lock the owner out, so
  // the shared one counts only tries with the right password. That caps guessing
  // the six-digit code from many addresses if the password ever leaks.
  function lockedOut(ip) {
    codeFailures = codeFailures.filter((at) => at > now() - 60 * 60_000);
    return codeFailures.length >= 10 || addresses.locked(ip);
  }

  // The owner's password and authenticator code, for every page that asks for them. A code is
  // good once, whichever page took it.
  async function checkOwner(ip, password, totp) {
    if (lockedOut(ip)) {
      audit('locked out', ip);
      return 'locked';
    }
    // Counted before the slow password check, so parallel tries cannot all slip
    // past the lock. A right answer takes its own count back.
    addresses.fail(ip);
    const passwordOk = await verifyPassword(String(password ?? ''), config.passwordHash);
    // Checked again after the wait, so a parallel burst cannot pass the shared cap.
    if (codeFailures.length >= 10) {
      audit('locked out', ip);
      return 'locked';
    }
    const step = verifyTotp(config.totpSecret, String(totp ?? ''), state.lastTotpStep, now());
    if (!passwordOk || step === null) {
      if (passwordOk) codeFailures.push(now());
      audit('failed sign-in', ip);
      return 'wrong';
    }
    addresses.forgive(ip);
    state.lastTotpStep = step;
    save();
    return 'ok';
  }

  function redirectBack(res, redirectUri, params) {
    const url = new URL(redirectUri);
    for (const [key, value] of Object.entries(params)) if (value !== undefined) url.searchParams.set(key, value);
    res.redirect(302, url.href);
  }

  const consentRouter = express.Router();
  consentRouter.post('/consent', express.urlencoded({ extended: false, limit: '16kb' }), async (req, res) => {
    const body = req.body ?? {};
    const id = String(body.request_id ?? '');
    const request = unseal(id);
    if (!request) {
      return page(res, 400, '<h1>This sign-in expired</h1><p>Start again from Claude.</p>');
    }
    if (body.action === 'deny') {
      return redirectBack(res, request.redirectUri, { error: 'access_denied', state: request.state });
    }
    const result = await checkOwner(req.ip, body.password, body.totp);
    if (result === 'locked') {
      return page(res, 429, '<h1>Too many attempts</h1><p>Wait, then start again from Claude.</p>');
    }
    if (result === 'wrong') return showForm(res, id, request, 'That password or code was wrong.');
    const code = randomToken();
    codes.set(code, { ...request, expiresAt: now() + CODE_TTL });
    audit('approved sign-in', request.clientId);
    return redirectBack(res, request.redirectUri, { code, state: request.state });
  });

  function takeGrant(client, code) {
    const grant = codes.get(code);
    if (!grant || grant.expiresAt <= now() || grant.clientId !== client.client_id) {
      throw new InvalidGrantError('code is invalid or expired');
    }
    return grant;
  }

  // ---------- the SDK provider ----------
  const provider = {
    clientsStore,
    async authorize(client, params, res) {
      // The SDK checks this against the registration; checked again here so the
      // code can only ever go to Claude, whatever the state file says.
      if (!config.redirectUris.includes(params.redirectUri)) throw new InvalidRequestError('redirect_uri not allowed');
      if (!sameResource(params.resource)) throw new InvalidTargetError('wrong resource');
      const request = {
        clientId: client.client_id,
        redirectUri: params.redirectUri,
        state: params.state,
        codeChallenge: params.codeChallenge,
        level: access() ?? 'read',
        expiresAt: now() + PENDING_TTL,
      };
      showForm(res, seal(request), request);
    },
    // The SDK asks for the challenge once per exchange attempt, so a code gets
    // one try: a wrong verifier spends it.
    async challengeForAuthorizationCode(client, code) {
      const grant = takeGrant(client, code);
      if (grant.tried) {
        codes.delete(code);
        throw new InvalidGrantError('code is invalid or expired');
      }
      grant.tried = true;
      return grant.codeChallenge;
    },
    async exchangeAuthorizationCode(client, code, _verifier, redirectUri, resource) {
      const grant = takeGrant(client, code);
      codes.delete(code);
      if (redirectUri && redirectUri !== grant.redirectUri) throw new InvalidGrantError('redirect_uri mismatch');
      if (!sameResource(resource)) throw new InvalidTargetError('wrong resource');
      return issue(client.client_id, randomToken(16), grant.level);
    },
    async exchangeRefreshToken(client, refreshToken, _scopes, resource) {
      const key = sha256(refreshToken);
      const spent = state.used[key];
      if (spent && spent.clientId === client.client_id) {
        // A refresh token used twice means a copy exists: end that session.
        revokeFamily(spent.family);
        save();
        audit('refresh token reused, session ended', client.client_id);
        throw new InvalidGrantError('refresh token was already used');
      }
      const record = state.refresh[key];
      if (!record || record.expiresAt <= now() || record.clientId !== client.client_id) {
        throw new InvalidGrantError('refresh token is invalid or expired');
      }
      if (!sameResource(resource)) throw new InvalidTargetError('wrong resource');
      if (raised(record)) {
        revokeFamily(record.family);
        save();
        audit('access was raised, session ended', client.client_id);
        throw new InvalidGrantError('access was raised since this sign-in: sign in again');
      }
      delete state.refresh[key];
      state.used[key] = record;
      return issue(client.client_id, record.family, record.level);
    },
    async verifyAccessToken(token) {
      const record = state.access[sha256(token)];
      if (!record || record.expiresAt <= now() || raised(record)) throw new InvalidTokenError('sign-in required');
      return {
        extra: { level: record.level },
        token,
        clientId: record.clientId,
        scopes: [SCOPE],
        expiresAt: Math.floor(record.expiresAt / 1000),
        resource: new URL(config.mcpUrl),
      };
    },
    async revokeToken(client, { token }) {
      const key = sha256(token);
      const record = state.refresh[key] ?? state.access[key];
      if (record?.clientId !== client.client_id) return;
      revokeFamily(record.family);
      save();
    },
  };

  return { provider, consentRouter, checkOwner };
}
