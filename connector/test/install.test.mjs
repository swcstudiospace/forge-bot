// Origin: wanda
// The tree against what the next install runs as root. install.sh is run up to its --allow-from
// check, whose file is missing on purpose, so it changes nothing.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';

const connector = path.join(import.meta.dirname, '..');
// install.sh needs GNU tools and findmnt, and will not let the tools run as root.
const skip = process.platform !== 'linux' || process.getuid() === 0;
// The overlap check is the first one on the tree. So a tree that passes it is refused by a later
// one: --allow-from, whose file is missing on purpose. In a clone inside a hidden folder, such as
// ~/.cache, the tree is hidden too, and the check for that comes before --allow-from.
const laterRefusal = fs.realpathSync(connector).includes('/.')
  ? /--tree may not be a hidden folder/
  : /--allow-from must be/;

// A checkout and a built folder beside it, not under /tmp, where install.sh accepts no tree.
function layout(t) {
  const base = fs.mkdtempSync(path.join(connector, 'install-test-'));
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
    assert.match(run.stderr, laterRefusal);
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

test('only a tree mounted read-only, with all that is mounted below it, passes', () => {
  const awk = path.join(connector, 'deploy/read-only.awk');
  const passes = (...mounts) => {
    const input = mounts.map(([at, options]) => `36 35 8:1 / ${at} ${options} shared:1 - ext4 /dev/sda1 rw\n`);
    return spawnSync('awk', ['-v', 'tree=/data/repos/app', '-f', awk], { input: input.join('') }).status === 0;
  };
  const root = ['/', 'rw,relatime'];
  const tree = ['/data/repos/app', 'ro,nosuid,relatime'];
  assert.ok(passes(root, tree, ['/data/repos/app-2', 'rw'], ['/data/repos/app/sub', 'ro']));
  assert.ok(!passes(root), 'the tree is not mounted');
  assert.ok(!passes(root, ['/data/repos/app', 'rw,relatime']), 'the tree is writable');
  assert.ok(!passes(root, tree, ['/data/repos/app/sub', 'rw']), 'a mount below it is writable');
  assert.ok(!passes(root, ['/data/repos/app/sub', 'ro']), 'only a mount below it is there');
  assert.ok(!passes());
});
