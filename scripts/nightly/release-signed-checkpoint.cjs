// A failed-job rerun of this protected release can restore attempt one's
// stapled DMG or resume an interrupted submission. The DMG supersedes the
// app if a later attempt progressed further. Upload only authenticated
// ciphertext because the repository's artifacts are public.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { execFileSync } = require('node:child_process');
const { strict: assert } = require('node:assert');

const env = process.env;
const mode = process.argv[2];
const pendingRoot = path.join(env.RUNNER_TEMP, 'release-pending-' + env.RELEASE_VARIANT + '-' + env.GITHUB_RUN_ATTEMPT);
const pendingName = kind => 'release-pending-' + env.RELEASE_VARIANT + '-' + env.GITHUB_RUN_ID + '-' + kind;
let pending;
if (mode === 'save-pending') {
  pending = env.PENDING_KIND;
  assert(['app', 'DMG'].includes(pending));
} else if (mode === 'restore-pending') {
  pending = ['DMG', 'app'].find(kind => existsEntry(path.join(pendingRoot, pendingName(kind))));
  if (!pending) process.exit(0);
}
const secret = env.CHECKPOINT_KEY;
delete env.CHECKPOINT_KEY;
if (!secret) {
  if (pending) throw new Error('Pending submission requires the release checkpoint key');
  console.log('Release private checkpoint unavailable. Using normal build and signing.');
  process.exit(0);
}
if (!/^[a-f0-9]{64}$/i.test(secret)) throw new Error('Invalid checkpoint key format');
const key = Buffer.from(secret, 'hex');
const attempt = Number(env.GITHUB_RUN_ATTEMPT);
const root = env.RUNNER_TEMP;
const variant = env.RELEASE_VARIANT;
const VARIANT_ARCHS = { arm64: 'arm64', x86_64: 'x86_64', universal: 'arm64 x86_64' };
assert(Object.prototype.hasOwnProperty.call(VARIANT_ARCHS, variant), 'Unsupported variant: ' + variant);

const dmgName = variant === 'universal' ? 'cmux-macos.dmg' : 'cmux-macos-' + variant + '.dmg';
const appName = 'cmux.app';
const bundleId = 'com.cmuxterm.app';
const team = '7WLXT3NR37';
const payload = pending === 'app' ? 'cmux-notary.zip' : dmgName;
const dir = pending ? path.join(pendingRoot, pendingName(pending)) : path.join(root, 'release-checkpoint-' + variant + '-' + attempt);
const receiptPath = path.join(root, 'accepted-release-dmg-' + variant);
const submission = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;

process.umask(0o077);
const sha = data => crypto.createHash('sha256').update(data).digest('hex');

assert.equal(env.GITHUB_REPOSITORY, 'manaflow-ai/cmux');
assert(env.GITHUB_EVENT_NAME === 'push' || env.GITHUB_EVENT_NAME === 'workflow_dispatch');
assert(env.GITHUB_JOB === 'build-sign-notarize' || env.GITHUB_JOB === 'build-sign-notarize-blacksmith');
assert.equal(env.GITHUB_WORKFLOW_SHA, env.GITHUB_SHA);
assert.match(env.GITHUB_RUN_ID, /^[1-9][0-9]*$/);
assert.match(env.GITHUB_SHA, /^[0-9a-f]{40}$/);
assert(env.GITHUB_REF && env.GITHUB_REF.startsWith('refs/'));
assert.equal(env.GITHUB_WORKFLOW_REF, 'manaflow-ai/cmux/.github/workflows/release.yml@' + env.GITHUB_REF);

const identity = JSON.stringify({
  schema: pending ? 'release-pending-v1' : 'release-signed-v1',
  pending,
  prepareSha: pending ? env.PREPARE_SHA || '' : undefined,
  draft: pending ? env.PREPARE_DRAFT || '' : undefined,
  repo: env.GITHUB_REPOSITORY,
  job: env.GITHUB_JOB,
  run: env.GITHUB_RUN_ID,
  attempt: pending ? undefined : 1,
  event: env.GITHUB_EVENT_NAME,
  ref: env.GITHUB_REF,
  workflow: env.GITHUB_SHA,
  variant,
  dmgName,
  team,
  bundle: bundleId,
  prepareTag: env.PREPARE_TAG || '',
  primaryVariant: env.PRIMARY_VARIANT || '',
});

function seal(id, bytes) {
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(Buffer.from(identity + '/' + id));
  const file = path.join(dir, sha(id) + '.bin');
  fs.writeFileSync(file, iv, { flag: 'wx', mode: 0o600 });
  fs.appendFileSync(file, cipher.update(bytes));
  fs.appendFileSync(file, cipher.final());
  fs.appendFileSync(file, cipher.getAuthTag());
}

function open(id) {
  const file = path.join(dir, sha(id) + '.bin');
  assert(fs.lstatSync(file).isFile());
  const data = fs.readFileSync(file);
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, data.subarray(0, 12));
  decipher.setAAD(Buffer.from(identity + '/' + id));
  decipher.setAuthTag(data.subarray(-16));
  const bytes = decipher.update(data.subarray(12, -16));
  decipher.final();
  return bytes;
}

const daemonAllowed = /^cmuxd-remote-[\w.-]+$/;

function validate(index) {
  assert.match(index.notary, submission);
  assert.match(index.hashes[payload], /^[a-f0-9]{64}$/);
  for (const name of Object.keys(index.hashes)) {
    if (name === payload) continue;
    assert.equal(path.dirname(name), 'remote-daemon-assets');
    assert(daemonAllowed.test(path.basename(name)));
  }
}

function existsEntry(p) {
  try {
    fs.lstatSync(p);
    return true;
  } catch (err) {
    if (err.code === 'ENOENT') return false;
    throw err;
  }
}

function installDir(from, target) {
  const absTarget = path.resolve(target);
  const parent = path.dirname(absTarget);
  fs.mkdirSync(parent, { recursive: true });
  const base = path.basename(absTarget);
  const tag = '.restore-' + process.pid + '-' + crypto.randomBytes(6).toString('hex');
  const next = path.join(parent, base + tag + '-next');
  const prev = path.join(parent, base + tag + '-prev');
  let copied = false;
  try {
    fs.renameSync(from, next);
  } catch (err) {
    if (err.code !== 'EXDEV') throw err;
    try {
      fs.cpSync(from, next, { recursive: true, errorOnExist: true, force: false, verbatimSymlinks: true });
    } catch (cpErr) {
      fs.rmSync(next, { recursive: true, force: true });
      throw cpErr;
    }
    copied = true;
  }
  let movedPrev = false;
  try {
    if (existsEntry(absTarget)) {
      fs.renameSync(absTarget, prev);
      movedPrev = true;
    }
    fs.renameSync(next, absTarget);
  } catch (err) {
    if (movedPrev && !existsEntry(absTarget)) {
      try { fs.renameSync(prev, absTarget); } catch (_) {}
    }
    fs.rmSync(next, { recursive: true, force: true });
    throw err;
  }
  if (movedPrev) fs.rmSync(prev, { recursive: true, force: true });
  if (copied) fs.rmSync(from, { recursive: true, force: true });
}

function save() {
  if (!pending) assert.equal(attempt, 1);
  const notary = pending ? env.PENDING_ID : fs.readFileSync(receiptPath, 'utf8').trim();
  assert.match(notary, submission);
  if (pending) fs.mkdirSync(pendingRoot, { recursive: true, mode: 0o700 });
  fs.mkdirSync(dir, { mode: 0o700 });
  const hashes = {};
  function add(name, file) {
    assert(fs.lstatSync(file).isFile());
    const bytes = fs.readFileSync(file);
    hashes[name] = sha(bytes);
    seal(name, bytes);
  }
  add(payload, payload);
  if (pending) assert.equal(hashes[payload], env.PENDING_DIGEST);
  if (fs.existsSync('remote-daemon-assets')) {
    assert(fs.lstatSync('remote-daemon-assets').isDirectory());
    for (const file of fs.readdirSync('remote-daemon-assets').filter(f => daemonAllowed.test(f))) {
      add('remote-daemon-assets/' + file, path.join('remote-daemon-assets', file));
    }
  }
  validate({ notary, hashes });
  seal('index', Buffer.from(JSON.stringify({ notary, hashes })));
  console.log('Sealed release ' + variant + ' (' + payload + '), submission ' + notary + ', SHA-256 ' + hashes[payload]);
  fs.appendFileSync(env.GITHUB_OUTPUT, 'sealed=true\n');
}

function native(command, ...args) {
  return execFileSync('/usr/bin/' + command, args, {
    encoding: 'utf8',
    timeout: 120000,
    env: { PATH: '/usr/bin:/bin:/usr/sbin:/sbin', HOME: env.HOME, TMPDIR: root },
  }).trim();
}

function restore() {
  assert(Number.isSafeInteger(attempt) && attempt > 1);
  const index = JSON.parse(open('index'));
  validate(index);
  const stage = fs.mkdtempSync(path.join(root, 'restore-release-'));
  for (const [name, digest] of Object.entries(index.hashes)) {
    const bytes = open(name);
    assert.equal(sha(bytes), digest);
    const file = path.join(stage, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, bytes, { flag: 'wx', mode: 0o600 });
  }
  const dmg = path.join(stage, dmgName);
  const mount = path.join(stage, 'volume');
  const app = path.join(stage, appName);
  const requirement = 'anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "' + team + '"';
  if (pending === 'app') {
    native('ditto', '-x', '-k', path.join(stage, payload), stage);
  } else {
    native('codesign', '--verify', '--strict', '-R', '=' + requirement, dmg);
    if (!pending) native('xcrun', 'stapler', 'validate', dmg);
    fs.mkdirSync(mount);
    native('hdiutil', 'attach', '-readonly', '-nobrowse', '-noautoopen', '-mountpoint', mount, dmg);
    try {
      const original = path.join(mount, appName);
      assert(fs.lstatSync(original).isDirectory());
      native('ditto', original, app);
    } finally {
      native('hdiutil', 'detach', mount);
    }
  }
  native('codesign', '--verify', '--deep', '--strict', '-R', '=' + requirement, app);
  if (pending !== 'app') native('xcrun', 'stapler', 'validate', app);
  const info = path.join(app, 'Contents/Info.plist');
  const read = k => native('plutil', '-extract', k, 'raw', '-o', '-', info);
  assert.equal(read('CFBundleIdentifier'), bundleId);
  const actualArchs = native('lipo', '-archs', path.join(app, 'Contents/MacOS', read('CFBundleExecutable')))
    .split(/\s+/).filter(Boolean).sort().join(' ');
  assert.equal(actualArchs, VARIANT_ARCHS[variant]);

  installDir(app, 'build-universal/Build/Products/Release/cmux.app');
  const daemonFrom = path.join(stage, 'remote-daemon-assets');
  if (fs.existsSync(daemonFrom)) {
    installDir(daemonFrom, 'remote-daemon-assets');
  }
  fs.copyFileSync(path.join(stage, payload), payload, fs.constants.COPYFILE_EXCL);
  if (pending) {
    fs.appendFileSync(env.GITHUB_OUTPUT, `pending=${pending}\nsubmission=${index.notary}\ndigest=${index.hashes[payload]}\n`);
  }
  fs.appendFileSync(env.GITHUB_OUTPUT, 'restored=true\n');
  console.log('Restored release ' + variant + ' (' + payload + '), submission ' + index.notary + ', SHA-256 ' + index.hashes[payload]);
}

if (mode === 'save' || mode === 'save-pending') save();
else if (mode === 'restore' || mode === 'restore-pending') restore();
else throw new Error('Expected save or restore');
