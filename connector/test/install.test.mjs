// Origin: wanda
// The tree against what the next install runs as root. install.sh is run up to its --allow-from
// check, whose file is missing on purpose, so it changes nothing.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

const connector = path.join(import.meta.dirname, '..');
// install.sh needs GNU tools and findmnt, and will not let the tools run as root.
const skip = process.platform !== 'linux' || process.getuid() === 0;
// Where the fixtures are made: not under /tmp or in a hidden folder, such as ~/.cache, because
// install.sh accepts no tree there.
const fixtures = fs.realpathSync(connector).includes('/.') ? os.homedir() : connector;
// The overlap check is the first one on the tree, so a tree that passes it reaches --allow-from,
// whose file is missing on purpose.
const pastOverlap = /--allow-from must be/;

// A checkout and a built folder beside it.
function layout(t) {
  const base = fs.mkdtempSync(path.join(fixtures, 'install-test-'));
  t.after(() => fs.rmSync(base, { recursive: true, force: true }));
  const repos = path.join(base, 'repos');
  const checkout = path.join(repos, 'checkout');
  const dist = path.join(base, 'dist');
  const bin = path.join(base, 'bin');
  for (const dir of [
    path.join(checkout, '.git'),
    path.join(dist, 'deploy'),
    path.join(dist, 'app/node_modules'),
    bin,
  ]) {
    fs.mkdirSync(dir, { recursive: true });
  }
  const script = path.join(dist, 'deploy/install.sh');
  fs.copyFileSync(path.join(connector, 'deploy/install.sh'), script);
  fs.writeFileSync(path.join(dist, 'wanda-bridge.tar.gz'), '');
  fs.writeFileSync(path.join(dist, 'source'), `${checkout}\n${checkout}/.git\n`);
  // The script asks for root; all it does before it stops only reads.
  fs.writeFileSync(path.join(bin, 'id'), '#!/bin/sh\necho 0\n', { mode: 0o755 });
  const install = (tree, access) =>
    spawnSync(
      'bash',
      [script, '--domain', 'wanda.example.com', '--tree', tree, '--access', access, '--allow-from', `${base}/missing`],
      { encoding: 'utf8', env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } },
    );
  return { base, repos, checkout, dist, install };
}

test('with read access the tree may be the checkout it was built from, or hold it', { skip }, (t) => {
  const { repos, checkout, install } = layout(t);
  for (const tree of [checkout, repos]) {
    const run = install(tree, 'read');
    assert.equal(run.status, 1);
    assert.match(run.stderr, pastOverlap);
  }
});

test('with edit or work access the tree stays apart from the checkout', { skip }, (t) => {
  const { repos, checkout, install } = layout(t);
  for (const access of ['edit', 'work']) {
    for (const tree of [checkout, repos]) {
      const run = install(tree, access);
      assert.equal(run.status, 1);
      assert.match(run.stderr, /--tree overlaps .*\/checkout/);
    }
  }
});

test('the built folder stays apart from the tree, whatever the access', { skip }, (t) => {
  const { base, dist, install } = layout(t);
  for (const access of ['read', 'edit', 'work']) {
    for (const tree of [dist, path.join(dist, 'deploy'), base]) {
      const run = install(tree, access);
      assert.equal(run.status, 1);
      assert.match(run.stderr, /--tree overlaps .*\/dist/);
    }
  }
});

test('only a tree that the mounts leave no way to write passes', () => {
  const awk = path.join(connector, 'deploy/read-only.awk');
  // Each mount: where, options, the folder of its device that it shows, and the device.
  const passes = (...mounts) => {
    const input = mounts.map(
      ([at, options, folder = '/', device = '8:1']) =>
        `36 35 ${device} ${folder} ${at} ${options} shared:1 - ext4 /dev/sda1 rw\n`,
    );
    const args = ['-v', 'tree=/data/me/repos/app', '-v', 'covered=/home /root /run /data/me', '-f', awk];
    return spawnSync('awk', args, { input: input.join('') }).status === 0;
  };
  const root = ['/', 'ro,relatime', '/', '9:9'];
  const data = ['/data', 'ro,relatime'];
  const tree = ['/data/me/repos/app', 'ro,nosuid,relatime', '/me/repos/app'];
  const shadowed = ['/home/me', 'rw,relatime', '/me'];
  const beside = ['/data/me/repos/app-2', 'rw', '/me/repos/app-2'];
  const state = ['/var/lib/wanda-bridge', 'rw', '/var/lib/wanda-bridge', '9:9'];
  assert.ok(passes(root, data, shadowed, tree, beside, state, ['/data/me/repos/app/sub', 'ro', '/x', '9:9']));
  assert.ok(!passes(root, data), 'the tree is not mounted');
  assert.ok(!passes(root, data, ['/data/me/repos/app', 'rw,relatime', '/me/repos/app']), 'the tree is writable');
  assert.ok(!passes(root, tree, ['/data/me/repos/app/sub', 'rw', '/x', '9:9']), 'a mount below it is writable');
  assert.ok(!passes(root, ['/data/me/repos/app/sub', 'ro']), 'only a mount below it is there');
  assert.ok(!passes(root, tree, ['/srv/app', 'rw', '/me/repos/app']), 'the same folder is writable elsewhere');
  assert.ok(!passes(root, tree, ['/srv/git', 'rw', '/me/repos/app/.git']), 'a folder of it is writable elsewhere');
  assert.ok(!passes(root, tree, ['/srv/disk', 'rw', '/']), 'its whole device is writable elsewhere');
  assert.ok(!passes());
});
