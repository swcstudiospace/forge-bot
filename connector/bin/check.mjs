#!/usr/bin/env node
// Origin: wanda
// Checks a running connector end to end, as a scripted MCP client that signs in the way Claude
// does. It prints one PASS or FAIL line per check and exits 0 only if every check passed.
//   node bin/check.mjs BASE_URL --secrets FILE [--approve TOOL]
// FILE holds PUBLIC_URL, OAUTH_CLIENT_ID, OAUTH_CLIENT_SECRET, OWNER_PASSWORD, TOTP_SECRET and
// TASK_TOKEN lines. TOOL is one that the owner's policy marks "ask"; the script answers the
// approvals of its own calls, and no other's.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { parseArgs } from 'node:util';
import { totpAt } from '../src/secrets.mjs';

const CALLBACK = 'https://claude.ai/api/mcp/auth_callback';
const HTTP_MS = 30_000;
// Above the longest that the bridge lets a call wait.
const CALL_MS = 300_000;
const ASKED_MS = 60_000;
const SECRETS = ['PUBLIC_URL', 'OAUTH_CLIENT_ID', 'OAUTH_CLIENT_SECRET', 'OWNER_PASSWORD', 'TOTP_SECRET', 'TASK_TOKEN'];
// Marks what this run makes, and tells its pending approvals from any other.
const RUN = `wanda-check-${crypto.randomBytes(6).toString('hex')}`;
const FILE = `${RUN}.txt`;

// Arguments with which each tool that --approve can name does something harmless.
const SAMPLES = {
  search: { pattern: RUN, path: '.' },
  write: { path: `${RUN}-asked.txt`, content: `${RUN}\n` },
  shell: { command: `echo ${RUN}` },
  job_start: { command: `echo ${RUN}` },
};

function usage(problem) {
  const tools = Object.keys(SAMPLES).join('|');
  console.error(`${problem}\nusage: node bin/check.mjs BASE_URL --secrets FILE [--approve ${tools}]`);
  process.exit(2);
}

function settings() {
  let parsed;
  try {
    parsed = parseArgs({
      allowPositionals: true,
      options: { secrets: { type: 'string' }, approve: { type: 'string' } },
    });
  } catch (error) {
    usage(error.message);
  }
  const { values, positionals } = parsed;
  if (positionals.length !== 1 || !values.secrets) usage('BASE_URL and --secrets are needed');
  if (values.approve && !Object.hasOwn(SAMPLES, values.approve)) usage(`--approve cannot try ${values.approve}`);
  const secrets = {};
  for (const line of fs.readFileSync(values.secrets, 'utf8').split('\n')) {
    const match = /^\s*(?:export\s+)?([A-Z_]+)=(.*?)\s*$/.exec(line);
    if (match) secrets[match[1]] = match[2].replace(/^(['"])(.*)\1$/, '$2');
  }
  const missing = SECRETS.filter((name) => !secrets[name]);
  if (missing.length) usage(`${values.secrets} lacks ${missing.join(', ')}`);
  return { base: positionals[0].replace(/\/+$/, ''), approve: values.approve, secrets };
}

const { base, approve, secrets } = settings();
let failed = false;

async function check(name, run) {
  try {
    await run();
    console.log(`PASS ${name}`);
    return true;
  } catch (error) {
    failed = true;
    console.log(`FAIL ${name}: ${String(error.message).replace(/\s+/g, ' ').slice(0, 500)}`);
    return false;
  }
}

const http = (path, options = {}) =>
  fetch(`${base}${path}`, { redirect: 'manual', signal: AbortSignal.timeout(HTTP_MS), ...options });

const form = (fields, headers = {}) => ({
  method: 'POST',
  headers: { 'content-type': 'application/x-www-form-urlencoded', ...headers },
  body: new URLSearchParams(fields).toString(),
});

// An authenticator code is taken once, so each is of a later time step than the last. The server
// also takes the step after the current one.
let lastStep = 0;
async function totp() {
  const step = Math.max(Math.floor(Date.now() / 30_000), lastStep + 1);
  const wait = (step - 1) * 30_000 - Date.now();
  if (wait > 0) await sleep(wait + 500);
  lastStep = step;
  return totpAt(secrets.TOTP_SECRET, step);
}

// Tries a sign-in with up to three codes, as an earlier run may have used the first ones.
async function withCode(attempt) {
  let status;
  for (let tries = 0; tries < 3; tries += 1) {
    const response = await attempt(await totp());
    const done = response.headers.get('location') ?? response.headers.get('set-cookie');
    if (done) return response;
    status = response.status;
    await response.body?.cancel();
    if (status === 429) break;
  }
  throw new Error(`the password or code was not taken (HTTP ${status})`);
}

async function signIn() {
  const verifier = crypto.randomBytes(32).toString('base64url');
  const resource = `${new URL(secrets.PUBLIC_URL).origin}/mcp`;
  const query = new URLSearchParams({
    response_type: 'code',
    client_id: secrets.OAUTH_CLIENT_ID,
    redirect_uri: CALLBACK,
    code_challenge: crypto.createHash('sha256').update(verifier).digest('base64url'),
    code_challenge_method: 'S256',
    state: RUN,
    resource,
  });
  const page = await http(`/authorize?${query}`);
  const requestId = /name="request_id" value="([^"]+)"/.exec(await page.text())?.[1];
  assert.ok(requestId, `/authorize showed no sign-in form (HTTP ${page.status})`);
  const approved = await withCode((code) =>
    http('/consent', form({ request_id: requestId, password: secrets.OWNER_PASSWORD, totp: code, action: 'approve' })),
  );
  const code = new URL(approved.headers.get('location')).searchParams.get('code');
  assert.ok(code, 'the sign-in gave no authorization code');
  const response = await http(
    '/token',
    form({
      grant_type: 'authorization_code',
      client_id: secrets.OAUTH_CLIENT_ID,
      client_secret: secrets.OAUTH_CLIENT_SECRET,
      code,
      code_verifier: verifier,
      redirect_uri: CALLBACK,
      resource,
    }),
  );
  const tokens = await response.json();
  assert.ok(tokens.access_token, `/token gave no access token (HTTP ${response.status})`);
  return tokens.access_token;
}

let accessToken;
let requests = 0;

async function rpc(method, params, signal = AbortSignal.timeout(HTTP_MS)) {
  requests += 1;
  const response = await http('/mcp', {
    method: 'POST',
    signal,
    headers: {
      authorization: `Bearer ${accessToken}`,
      'content-type': 'application/json',
      accept: 'application/json, text/event-stream',
    },
    body: JSON.stringify({ jsonrpc: '2.0', id: requests, method, params }),
  });
  assert.equal(response.status, 200, `${method} answered HTTP ${response.status}`);
  const body = await response.json();
  assert.ok(body.result, `${method} failed: ${body.error?.message}`);
  return body.result;
}

async function call(name, args, signal) {
  const result = await rpc('tools/call', { name, arguments: args }, signal);
  return { isError: Boolean(result.isError), text: result.content[0].text };
}

// The value of the attribute `name` in an HTML tag.
const attribute = (tag, name) => new RegExp(`\\s${name}="([^"]*)"`).exec(tag)?.[1];
const inputs = (html) => html.match(/<input\b[^>]*>/g) ?? [];

let ownerCookie;

async function approvalsPage() {
  const response = await http('/approvals', { headers: ownerCookie ? { cookie: ownerCookie } : {} });
  assert.equal(response.status, 200, `/approvals answered HTTP ${response.status}`);
  return response.text();
}

async function ownerSignIn() {
  const html = await approvalsPage();
  const fields = inputs(html).filter((tag) => attribute(tag, 'type') !== 'hidden');
  const password = fields.find((tag) => attribute(tag, 'type') === 'password');
  const code = fields.find((tag) => tag !== password);
  assert.ok(password && code, '/approvals showed no sign-in form');
  const response = await withCode((value) =>
    http(
      '/approvals/sign-in',
      form({ [attribute(password, 'name')]: secrets.OWNER_PASSWORD, [attribute(code, 'name')]: value }),
    ),
  );
  ownerCookie = response.headers.get('set-cookie').split(';')[0];
}

// Answers the pending approval of this run's call, if one shows before the call has ended.
async function answerOwn(allow, ended) {
  const deadline = Date.now() + ASKED_MS;
  while (!ended()) {
    assert.ok(Date.now() < deadline, 'the call was neither answered nor shown on /approvals');
    const html = await approvalsPage();
    // Each approval shows its arguments, then the forms that answer it.
    const own = html.split('<pre').find((part) => part.split('</pre>')[0].includes(RUN));
    if (own) {
      const tags = inputs(own);
      const value = (name) => attribute(tags.find((tag) => attribute(tag, 'name') === name) ?? '', 'value');
      const approval = value('approval');
      const csrf = value('csrf');
      assert.ok(approval && csrf, 'the pending approval has no form to answer it');
      const response = await http(
        '/approvals/answer',
        form({ approval, action: allow ? 'approve' : 'deny', csrf }, { cookie: ownerCookie }),
      );
      assert.equal(response.status, 303, `/approvals/answer answered HTTP ${response.status}`);
      return true;
    }
    await sleep(300);
  }
  return false;
}

// Starts a tool call. `asked` settles once the call's approval is answered (true), or once it is
// known that none will be (false).
function send(name, args, { allow = true, signal } = {}) {
  const abandon = new AbortController();
  const signals = [abandon.signal, AbortSignal.timeout(CALL_MS), ...(signal ? [signal] : [])];
  let ended = false;
  const result = call(name, args, AbortSignal.any(signals)).finally(() => {
    ended = true;
  });
  const asked =
    name === approve
      ? answerOwn(allow, () => ended).catch((error) => {
          abandon.abort();
          throw error;
        })
      : Promise.resolve(false);
  // Both are awaited later, where a failure is reported.
  result.catch(() => {});
  asked.catch(() => {});
  return { result, asked };
}

async function tool(name, args) {
  const sent = send(name, args);
  await sent.asked;
  return sent.result;
}

async function succeed(name, args) {
  const result = await tool(name, args);
  assert.ok(!result.isError, `${name} failed: ${result.text}`);
  return result.text;
}

// That `file` has one line, so the command that appends to it ran once.
async function ranOnce(file) {
  const text = await succeed('shell', { command: `printf 'lines=%s.' $(($(wc -l < ${file})))` });
  assert.match(text, /"stdout":"lines=1\."/, `the command did not run exactly once: ${text}`);
}

async function taskApi(path, options = {}) {
  const response = await http(path, {
    ...options,
    headers: { authorization: `Bearer ${secrets.TASK_TOKEN}`, 'content-type': 'application/json' },
  });
  const body = await response.json();
  assert.ok(response.ok, `${options.method ?? 'GET'} ${path} answered HTTP ${response.status}: ${body.error}`);
  return body;
}

async function shellChecks() {
  await check('a shell call repeated with its call_id is answered again and runs once', async () => {
    const file = `${RUN}-once.txt`;
    const args = { command: `echo ran >> ${file}; date +%s%N`, call_id: `${RUN}-once` };
    const first = await succeed('shell', args);
    assert.equal(await succeed('shell', args), first, 'the second answer differs from the first');
    await ranOnce(file);
  });

  await check('a request aborted mid-call and repeated with its call_id runs once', async () => {
    const file = `${RUN}-cut.txt`;
    const args = { command: `echo ran >> ${file}; sleep 5; date +%s%N`, call_id: `${RUN}-cut` };
    const gone = new AbortController();
    const first = send('shell', args, { signal: gone.signal });
    await first.asked;
    await sleep(2000);
    gone.abort();
    await assert.rejects(first.result, { name: 'AbortError' }, 'the call ended before it could be aborted');
    await succeed('shell', args);
    await ranOnce(file);
  });
}

async function taskCheck(access) {
  let id;
  let reported = false;
  await check('a task is created, taken, worked on, reported and read back', async () => {
    const created = await taskApi('/tasks', {
      method: 'POST',
      body: JSON.stringify({ title: RUN, instructions: 'A check of the connector.', source: 'check.mjs' }),
    });
    id = created.id;
    assert.equal(created.status, 'queued');
    assert.ok((await succeed('wanda_tasks', {})).includes(id), 'wanda_tasks does not list the task');
    await succeed('wanda_task_take', { task: id });
    if (access === 'work') await succeed('shell', { command: `echo ${RUN}`, task: id });
    else await succeed('list', { path: '.', task: id });
    const report = `${RUN} finished`;
    await succeed('wanda_task_report', { task: id, status: 'done', report });
    reported = true;
    const task = await taskApi(`/tasks/${id}`);
    assert.equal(task.status, 'done');
    assert.equal(task.report, report);
  });
  // A task of this run is not left for Claude to work on.
  if (id && !reported) {
    await check('the unfinished task is closed', async () => {
      await call('wanda_task_take', { task: id });
      const closed = await call('wanda_task_report', { task: id, status: 'failed', report: 'the check failed' });
      assert.ok(!closed.isError, closed.text);
    });
  }
}

async function approvalChecks() {
  const args = SAMPLES[approve];
  for (const [name, allow] of [
    [`an approved ${approve} call runs`, true],
    [`a denied ${approve} call is refused`, false],
  ]) {
    await check(name, async () => {
      const sent = send(approve, args, { allow });
      assert.ok(await sent.asked, `the call ended without asking: is ${approve} marked "ask"?`);
      const result = await sent.result;
      if (allow) assert.ok(!result.isError, result.text);
      else assert.ok(result.isError && result.text.includes('[not_executed'), `it was not refused: ${result.text}`);
    });
  }
}

async function main() {
  const signedIn = await check('sign in with OAuth', async () => {
    accessToken = await signIn();
  });
  if (!signedIn) return;

  let access;
  const listed = await check('tools/list', async () => {
    const names = (await rpc('tools/list', {})).tools.map((each) => each.name);
    for (const name of ['wanda_status', 'wanda_tasks', 'wanda_task_take', 'wanda_task_report', 'read', 'list']) {
      assert.ok(names.includes(name), `${name} is not listed`);
    }
    const status = await call('wanda_status', {});
    access = /"access":"(read|edit|work)"/.exec(status.text)?.[1];
    assert.ok(access, `wanda_status names no access: ${status.text}`);
  });
  if (!listed) return;

  if (access !== 'work') console.log(`SKIP shell checks: the access is ${access}, not work`);
  // A call of the tool that asks is approved in every check, which needs the owner signed in.
  if (approve && !(await check('the owner signs in on /approvals', ownerSignIn))) return;

  if (access !== 'read') {
    await check('a file is written, then read', async () => {
      await succeed('write', { path: FILE, content: `${RUN}\n` });
      const text = await succeed('read', { path: FILE });
      assert.ok(text.includes(`1:${RUN}`), `the file reads back as ${text}`);
    });
  }
  if (approve) await approvalChecks();
  if (access === 'work') await shellChecks();
  await taskCheck(access);

  if (access === 'work') {
    await check('the files of this run are removed', () => succeed('shell', { command: `rm -f -- ${RUN}*` }));
  } else if (access === 'edit') {
    console.log(`NOTE no tool removes files without work access: ${RUN}* stays in the work tree`);
  }
}

await main();
process.exit(failed ? 1 : 0);
