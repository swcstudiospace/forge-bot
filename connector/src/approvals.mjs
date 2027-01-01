// Origin: wanda
// The owner's approvals page: the calls that wait because the owner's policy says `ask`, each to
// approve or deny. Signing in takes the owner's password and authenticator code, and lasts a
// quarter of an hour. What a call says comes from the model, so all of it is escaped.
import express from 'express';
import { escapeHtml, page, sameSecret } from './auth.mjs';
import { randomToken, sha256 } from './secrets.mjs';

const COOKIE = '__Host-wanda-owner';
const SESSION_SECONDS = 15 * 60;
const REFRESH_SECONDS = 10;
const TITLE = 'Wanda approvals';

function cookie(req, name) {
  for (const pair of String(req.headers.cookie ?? '').split(';')) {
    const [key, ...value] = pair.trim().split('=');
    if (key === name) return value.join('=');
  }
  return null;
}

function showSignIn(res, status, message = '') {
  page(
    res,
    status,
    '<h1>Sign in to approve</h1>' +
      (message ? `<p role="alert" style="color:#b00"><b>${escapeHtml(message)}</b></p>` : '') +
      '<form method="post" action="/approvals/sign-in">' +
      '<label>Owner password<input type="password" name="password" autocomplete="current-password" required autofocus></label>' +
      '<label>Authenticator code<input name="totp" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}" required></label>' +
      '<button>Sign in</button></form>',
    { title: TITLE },
  );
}

// What would not show, or would reorder what does (controls, bidirectional and other format
// characters, line separators), as the escapes that JSON has for it.
const visible = (text) =>
  String(text).replace(/[\u007f-\u009f\p{Cf}\p{Zl}\p{Zp}]/gu, (character) =>
    character
      .split('')
      .map((unit) => `\\u${unit.charCodeAt(0).toString(16).padStart(4, '0')}`)
      .join(''),
  );

// Whether a page elsewhere sent this. Such a page could give wrong passwords from the owner's browser
// until the owner is locked out. A client that is no browser does not say where it comes from.
const fromElsewhere = (req) => !['same-origin', 'none', undefined].includes(req.headers['sec-fetch-site']);

function entry(approval, csrf) {
  const task = approval.task ? `Task ${escapeHtml(approval.task)}. ` : '';
  return (
    `<section><h2>${escapeHtml(visible(approval.name))}</h2><p>${task}Asked at ${escapeHtml(approval.asked_at)}.</p>` +
    // In the order of the bytes that run, whatever the letters' own direction.
    '<pre style="white-space:pre-wrap;overflow-wrap:anywhere;direction:ltr;unicode-bidi:bidi-override">' +
    `${escapeHtml(visible(approval.args))}</pre>` +
    '<form method="post" action="/approvals/answer">' +
    `<input type="hidden" name="approval" value="${escapeHtml(approval.approval)}">` +
    `<input type="hidden" name="csrf" value="${escapeHtml(csrf)}">` +
    '<button name="action" value="approve">Approve</button><button name="action" value="deny">Deny</button>' +
    '</form></section>'
  );
}

function showProblem(res, status, message) {
  page(res, status, `<h1>${escapeHtml(message)}</h1><p><a href="/approvals">Back to approvals</a></p>`, {
    title: TITLE,
  });
}

export function approvalsRouter({ bridge, checkOwner, log, now = Date.now }) {
  const sessions = new Map(); // hash of the cookie -> { csrf, expiresAt }
  const form = express.urlencoded({ extended: false, limit: '16kb' });

  function session(req) {
    const value = cookie(req, COOKIE);
    const found = value ? sessions.get(sha256(value)) : undefined;
    return found && found.expiresAt > now() ? found : null;
  }

  function startSession(res) {
    for (const [key, held] of sessions) if (held.expiresAt <= now()) sessions.delete(key);
    const value = randomToken();
    sessions.set(sha256(value), { csrf: randomToken(), expiresAt: now() + SESSION_SECONDS * 1000 });
    res.set('Set-Cookie', `${COOKIE}=${value}; HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age=${SESSION_SECONDS}`);
  }

  const router = express.Router();

  router.get('/approvals', async (req, res) => {
    const signedIn = session(req);
    if (!signedIn) return showSignIn(res, 200);
    const answer = await bridge.approvals();
    res.set('Refresh', String(REFRESH_SECONDS));
    if (!answer.ok) return showProblem(res, 503, answer.content);
    const waiting = answer.content.approvals;
    const list = waiting.length
      ? waiting.map((approval) => entry(approval, signedIn.csrf)).join('')
      : '<p>Nothing is waiting.</p>';
    return page(res, 200, `<h1>Calls waiting for you</h1>${list}`, { title: TITLE });
  });

  router.post('/approvals/sign-in', form, async (req, res) => {
    if (fromElsewhere(req)) return showProblem(res, 403, 'Sign in on this page');
    const result = await checkOwner(req.ip, req.body?.password, req.body?.totp);
    if (result === 'locked') return showProblem(res, 429, 'Too many attempts. Wait, then sign in again.');
    if (result !== 'ok') return showSignIn(res, 200, 'That password or code was wrong.');
    startSession(res);
    return res.redirect(303, '/approvals');
  });

  router.post('/approvals/answer', form, async (req, res) => {
    const signedIn = session(req);
    const { approval, action, csrf } = req.body ?? {};
    if (!signedIn || typeof csrf !== 'string' || !sameSecret(csrf, signedIn.csrf)) {
      return showProblem(res, 403, 'Sign in again');
    }
    if (typeof approval !== 'string' || (action !== 'approve' && action !== 'deny')) {
      return showProblem(res, 400, 'That form was not understood');
    }
    const answer = await bridge.approve(approval, action === 'approve');
    if (!answer.ok) return showProblem(res, answer.status === 'not_found' ? 404 : 503, answer.content);
    log(`[approvals] ${new Date(now()).toISOString()} ${action} ${approval} ${req.ip}`);
    return res.redirect(303, '/approvals');
  });

  return router;
}
