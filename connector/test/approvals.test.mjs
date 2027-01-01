// Origin: wanda
import assert from 'node:assert/strict';
import test from 'node:test';
import { PASSWORD, startConnector, TASK } from './helpers.mjs';

const PENDING = {
  approval: 'fedcba9876543210',
  name: 'shell<b>',
  args: '{\n  "command": "</pre><script>alert(1)</script> \u202etxt.exe\u200b\u{e0041}"\n}',
  task: TASK.id,
  asked_at: '2026-01-02T03:04:05Z',
};
const COOKIE = '__Host-wanda-owner';

async function owner(t, options) {
  const c = await startConnector(t, {
    bridgeOptions: { ops: { approvals: () => ({ ok: true, content: { approvals: [PENDING] } }) } },
    ...options,
  });
  const post = (path, fields, { cookie, ip } = {}) =>
    fetch(`${c.base}${path}`, {
      method: 'POST',
      redirect: 'manual',
      headers: {
        'content-type': 'application/x-www-form-urlencoded',
        ...(cookie ? { cookie } : {}),
        ...(ip ? { 'x-forwarded-for': ip } : {}),
      },
      body: new URLSearchParams(fields).toString(),
    });
  const show = async (cookie) => {
    const response = await fetch(`${c.base}/approvals`, { headers: cookie ? { cookie } : {} });
    return { response, html: await response.text() };
  };
  // The names of the form's fields are the page's own; a browser sends what the page names.
  async function signIn({ password = PASSWORD, code = c.code(), ip } = {}) {
    const { html } = await show();
    const inputs = [...html.matchAll(/<input[^>]*>/g)].map(([input]) => ({
      name: /name="([^"]+)"/.exec(input)?.[1],
      secret: input.includes('type="password"'),
    }));
    const fields = {
      [inputs.find((input) => input.secret).name]: password,
      [inputs.find((input) => !input.secret).name]: code,
    };
    const response = await post('/approvals/sign-in', fields, { ip });
    const set = response.headers.getSetCookie().find((line) => line.startsWith(`${COOKIE}=`));
    return { response, set, cookie: set?.split(';')[0] };
  }
  const csrfOf = async (cookie) => /name="csrf" value="([^"]+)"/.exec((await show(cookie)).html)[1];
  const answers = () => c.fake.calls.filter((message) => message.op === 'approve');
  return { c, post, show, signIn, csrfOf, answers };
}

test('without a sign-in the page shows the form and nothing that waits', async (t) => {
  const o = await owner(t);
  for (const cookie of [undefined, `${COOKIE}=forged`]) {
    const { response, html } = await o.show(cookie);
    assert.equal(response.status, 200);
    assert.match(html, /action="\/approvals\/sign-in"/);
    assert.ok(!html.includes(PENDING.approval));
  }
  assert.equal(o.c.fake.calls.length, 0);
});

test('a sign-in sets a cookie that scripts and other sites cannot use', async (t) => {
  const o = await owner(t);
  const { set } = await o.signIn();
  const attributes = set
    .split(';')
    .slice(1)
    .map((part) => part.trim().toLowerCase());
  for (const wanted of ['httponly', 'secure', 'samesite=strict', 'path=/', 'max-age=900']) {
    assert.ok(attributes.includes(wanted), wanted);
  }
});

test('a page elsewhere cannot lock the owner out with wrong passwords', async (t) => {
  const o = await owner(t);
  for (let i = 0; i < 5; i += 1) {
    const response = await fetch(`${o.c.base}/approvals/sign-in`, {
      method: 'POST',
      redirect: 'manual',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': 'cross-site' },
      body: new URLSearchParams({ password: 'guess', totp: '000000' }).toString(),
    });
    assert.equal(response.status, 403);
  }
  assert.ok((await o.signIn()).set);
});

test('a wrong password or code gives no session', async (t) => {
  const o = await owner(t);
  assert.equal((await o.signIn({ password: 'guess' })).set, undefined);
  assert.equal((await o.signIn({ code: 'nope' })).set, undefined);
});

test('the page shows what waits, escaped, and refreshes itself', async (t) => {
  const o = await owner(t);
  const { cookie } = await o.signIn();
  const { response, html } = await o.show(cookie);
  assert.ok(!html.includes('<script>'));
  assert.ok(!html.includes('shell<b>'));
  assert.match(html, /shell&lt;b&gt;/);
  assert.match(html, /<pre[^>]*>[^<]*&lt;\/pre&gt;&lt;script&gt;alert\(1\)/);
  assert.ok(html.includes(TASK.id));
  // What would hide or reorder text is shown as its escape.
  assert.ok(html.includes('\\u202etxt.exe\\u200b\\udb40\\udc41'));
  assert.doesNotMatch(html, /[\u200b\u202e\u{e0041}]/u);
  assert.ok(response.headers.get('refresh')?.startsWith('10') || /http-equiv="refresh" content="10/.test(html));
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.equal(response.headers.get('x-frame-options'), 'DENY');
  assert.match(response.headers.get('content-security-policy'), /default-src 'none'.*frame-ancestors 'none'/);
});

test('approve and deny reach the bridge as what they say', async (t) => {
  const o = await owner(t);
  const { cookie } = await o.signIn();
  const csrf = await o.csrfOf(cookie);
  for (const action of ['approve', 'deny']) {
    const response = await o.post('/approvals/answer', { approval: PENDING.approval, action, csrf }, { cookie });
    assert.equal(response.status, 303);
    assert.equal(response.headers.get('location'), '/approvals');
  }
  assert.deepEqual(
    o.answers().map((message) => [message.approval, message.allow]),
    [
      [PENDING.approval, true],
      [PENDING.approval, false],
    ],
  );
});

test('an answer needs the session and its own CSRF token', async (t) => {
  const o = await owner(t);
  const first = await o.signIn();
  const second = await o.signIn({ code: o.c.code(1) });
  const csrf = await o.csrfOf(first.cookie);
  const fields = { approval: PENDING.approval, action: 'approve', csrf };
  for (const [sent, cookie] of [
    [fields, undefined],
    [fields, `${COOKIE}=forged`],
    [fields, second.cookie],
    [{ ...fields, csrf: 'forged' }, first.cookie],
    [{ approval: PENDING.approval, action: 'approve' }, first.cookie],
  ]) {
    assert.equal((await o.post('/approvals/answer', sent, { cookie })).status, 403);
  }
  assert.equal(o.answers().length, 0);
});

test('a session ends after fifteen minutes', async (t) => {
  let time = Date.now();
  const o = await owner(t, { clock: () => time });
  const { cookie } = await o.signIn();
  const csrf = await o.csrfOf(cookie);
  time += 16 * 60_000;
  assert.ok(!(await o.show(cookie)).html.includes(PENDING.approval));
  const fields = { approval: PENDING.approval, action: 'approve', csrf };
  assert.equal((await o.post('/approvals/answer', fields, { cookie })).status, 403);
  assert.equal(o.answers().length, 0);
});

test('wrong tries here and at Claude’s sign-in lock the same address', async (t) => {
  const o = await owner(t);
  for (let i = 0; i < 5; i += 1) await o.signIn({ password: 'guess', ip: '2001:db8::7' });
  assert.equal((await o.signIn({ ip: '2001:db8::7' })).set, undefined);
  const { requestId } = await o.c.startSignIn(o.c.client.client_id);
  const consent = await fetch(`${o.c.base}/consent`, {
    method: 'POST',
    redirect: 'manual',
    headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': '2001:db8::7' },
    body: new URLSearchParams({
      request_id: requestId,
      password: PASSWORD,
      totp: o.c.code(),
      action: 'approve',
    }).toString(),
  });
  assert.equal(consent.status, 429);
});

test('a code serves once across both pages, and Claude can still sign in', async (t) => {
  const o = await owner(t);
  const code = o.c.code();
  assert.ok((await o.signIn({ code })).set);
  const { requestId } = await o.c.startSignIn(o.c.client.client_id);
  assert.equal((await o.c.consent(requestId, { totp: code })).status, 200);
  assert.equal((await o.c.consent(requestId, { totp: o.c.code(1) })).status, 302);
});
