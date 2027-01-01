#!/usr/bin/env node
// Origin: cosmo:cosmo-connector/bin/setup.mjs
// Make the owner's sign-in secrets and the task creator's token. Run it yourself: the password,
// the authenticator secret and the token are printed once, to your terminal, and nowhere else.
//   node bin/setup.mjs https://wanda.example.com env-file
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { base32Encode, hashPassword, randomToken } from '../src/secrets.mjs';

const [publicUrl, target] = process.argv.slice(2);
let url;
try {
  url = new URL(publicUrl);
} catch {
  url = null;
}
if (url?.protocol !== 'https:' || url.pathname !== '/' || !target) {
  console.error('usage: node bin/setup.mjs https://wanda.example.com env-file');
  process.exit(2);
}

const password = randomToken(24);
const totpSecret = base32Encode(crypto.randomBytes(20));
const clientId = `wanda-${randomToken(12)}`;
const clientSecret = randomToken(32);
const taskToken = randomToken(32);
const lines = [
  `PUBLIC_URL=${url.origin}`,
  `OWNER_PASSWORD_HASH=${hashPassword(password)}`,
  `TOTP_SECRET=${totpSecret}`,
  `OAUTH_CLIENT_ID=${clientId}`,
  `OAUTH_CLIENT_SECRET=${clientSecret}`,
  `TASK_TOKEN=${taskToken}`,
  '',
].join('\n');

fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o700 });
try {
  fs.writeFileSync(target, lines, { mode: 0o600, flag: 'wx' });
} catch (error) {
  if (error.code !== 'EEXIST') throw error;
  console.error(`${target} already exists. Delete it first if you want new secrets.`);
  process.exit(1);
}

const label = encodeURIComponent(`Wanda connector:${url.host}`);
console.log(`Wrote ${target}

Save these now. They are not shown again.

  Connector URL:         ${url.origin}/mcp
  OAuth client ID:       ${clientId}
  OAuth client secret:   ${clientSecret}
  Owner password:        ${password}
  Authenticator secret:  ${totpSecret}
  Authenticator link:    otpauth://totp/${label}?secret=${totpSecret}&issuer=Wanda
  Task token:            ${taskToken}
`);
