// Only a failed-job rerun of the same protected push can reuse attempt one's
// finished package. Artifacts in this repo are public. Upload ciphertext only.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { execFileSync } = require('node:child_process');
const { strict: assert } = require('node:assert');
const env = process.env;
const mode = process.argv[2];
const secret = env.CHECKPOINT_KEY;
delete env.CHECKPOINT_KEY;
if (!secret) {
  console.log('Nightly private checkpoint unavailable. Using normal signing.');
  process.exit(0);
}
if (!/^[a-f0-9]{64}$/i.test(secret)) throw new Error('Invalid checkpoint key format');
const key = Buffer.from(secret, 'hex');
const build = env.NIGHTLY_BUILD;
const attempt = Number(env.GITHUB_RUN_ATTEMPT);
const root = env.RUNNER_TEMP;
const variant = env.NIGHTLY_VARIANT;
const job = env.GITHUB_JOB;
const VARIANT_ARCHS = { arm64: 'arm64', x86_64: 'x86_64', universal: 'arm64 x86_64' };
assert(Object.prototype.hasOwnProperty.call(VARIANT_ARCHS, variant), 'Unsupported variant: ' + variant);
const isOneJob = job === 'nightly-next-one';
const isMatrixJob = job === 'build-sign-notarize-nightly';
assert(isOneJob || isMatrixJob, 'Unsupported job: ' + job);

const dir = isOneJob
  ? path.join(root, 'nightly-checkpoint-' + attempt)
  : path.join(root, 'nightly-checkpoint-' + variant + '-' + attempt);
const dmgPrefix = isOneJob ? 'cmux-nightly-next-macos' : env.CHANNEL_DMG_PREFIX;
assert.match(dmgPrefix, /^[A-Za-z0-9._-]+$/);
const release = dmgPrefix + '-' + variant + '.dmg';
const immutable = dmgPrefix + '-' + variant + '-' + build + '.dmg';
const appName = env.CHANNEL_APP_NAME + '.app';
const team = '7WLXT3NR37';
process.umask(0o077);
const sha = data => crypto.createHash('sha256').update(data).digest('hex');

assert.equal(env.GITHUB_REPOSITORY, 'manaflow-ai/cmux');
assert.match(env.GITHUB_RUN_ID, /^[1-9][0-9]*$/);
assert.equal(env.GITHUB_WORKFLOW_SHA, env.GITHUB_SHA);
assert.match(env.BUILD_SHA, /^[0-9a-f]{40}$/);
assert.match(env.GITHUB_SHA, /^[0-9a-f]{40}$/);
assert.match(env.CHANNEL_BUNDLE_ID, /^[A-Za-z0-9.-]+$/);
assert.match(appName, /^[A-Za-z0-9 ._-]+\.app$/);
assert.equal(env.NIGHTLY_DMG_RELEASE, release);
assert.equal(env.NIGHTLY_DMG_IMMUTABLE, immutable);

let identity;
if (isOneJob) {
  assert.equal(env.GITHUB_EVENT_NAME, 'push');
  assert.equal(env.GITHUB_REF, 'refs/heads/nightly-next');
  assert.equal(env.GITHUB_WORKFLOW_REF, 'manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/nightly-next');
  assert.equal(build, env.GITHUB_RUN_ID + '01');
  assert.equal(variant, 'arm64');
  assert.equal(env.TRACK, 'nightly-next');
  assert.match(env.PREBUILD_SHA256, /^[0-9a-f]{64}$/);
  identity = JSON.stringify({
    schema: 'nightly-signed-v1', repo: env.GITHUB_REPOSITORY, job,
    run: env.GITHUB_RUN_ID, attempt: 1, ref: env.GITHUB_REF, workflow: env.GITHUB_SHA,
    source: env.BUILD_SHA, build, variant, team, appName,
    bundle: env.CHANNEL_BUNDLE_ID, channel: env.SIGN_CHANNEL, version: env.NIGHTLY_MARKETING_VERSION,
    cef: env.CHECKPOINT_CEF, languages: env.CHECKPOINT_LANGUAGES, tools: env.CHECKPOINT_TOOLS,
    prebuild: env.PREBUILD_SHA256, infra: env.CI_INFRA_RUN_REF,
  });
} else {
  assert(env.GITHUB_EVENT_NAME === 'push' || env.GITHUB_EVENT_NAME === 'workflow_dispatch');
  assert(env.TRACK === 'rc' || env.TRACK === 'nightly-next');
  if (env.TRACK === 'rc') {
    assert(env.GITHUB_REF.startsWith('refs/heads/rc/'));
  } else {
    assert.equal(env.GITHUB_REF, 'refs/heads/nightly-next');
  }
  assert.equal(env.GITHUB_WORKFLOW_REF, 'manaflow-ai/cmux/.github/workflows/nightly.yml@' + env.GITHUB_REF);
  assert.match(build, /^[1-9][0-9]*$/);
  identity = JSON.stringify({
    schema: 'nightly-signed-matrix-v1', repo: env.GITHUB_REPOSITORY, job,
    run: env.GITHUB_RUN_ID, attempt: 1, event: env.GITHUB_EVENT_NAME, ref: env.GITHUB_REF,
    workflow: env.GITHUB_SHA, source: env.BUILD_SHA, build, variant, team, appName,
    bundle: env.CHANNEL_BUNDLE_ID, channel: env.SIGN_CHANNEL, track: env.TRACK,
    dmgPrefix, version: env.NIGHTLY_MARKETING_VERSION,
    cef: env.CHECKPOINT_CEF, languages: env.CHECKPOINT_LANGUAGES, tools: env.CHECKPOINT_TOOLS,
    infra: env.CI_INFRA_RUN_REF,
  });
}

// Individually authenticate each file and its role. The sealed index also pins
// the complete set and hashes so two valid checkpoints cannot be mixed.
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
const groups = {
  'remote-daemon-assets': /^cmuxd-remote-[\w.-]+$/,
  'cef-runtime': /^(?:reused|cef-runtime(?:\.json|-[a-f0-9]{16}\.tar\.xz))$/,
  'language-packs': /^(?:language-packs\.json|[\w.-]+\.tar\.zst)$/,
  'language-packs/tools': /^(?:tool-packs\.json|[\w.-]+\.tar\.zst)$/,
};
function location(group) {
  return group === 'remote-daemon-assets' ? group : path.join(root, group);
}
const submission = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
function validate(index) {
  assert.match(index.notary, submission);
  assert.match(index.hashes[immutable], /^[a-f0-9]{64}$/);
  const hashes = index.hashes;
  if (isOneJob || fs.existsSync('remote-daemon-assets') || Object.keys(hashes).some(k => k.startsWith('remote-daemon-assets/'))) {
    assert(hashes['remote-daemon-assets/cmuxd-remote-manifest-' + build + '.json']);
  }
  if (env.CHECKPOINT_CEF === 'true') assert(hashes['cef-runtime/cef-runtime.json']);
  if (env.CHECKPOINT_LANGUAGES === 'true') assert(hashes['language-packs/language-packs.json']);
  for (const name of Object.keys(hashes)) {
    if (name !== immutable) assert(groups[path.dirname(name)]?.test(path.basename(name)));
  }
}
function receiptFile() {
  return isOneJob
    ? path.join(root, 'accepted-dmg-' + build)
    : path.join(root, 'accepted-dmg-' + variant + '-' + build);
}
function save() {
  assert.equal(attempt, 1);
  const notary = fs.readFileSync(receiptFile(), 'utf8').trim();
  assert.match(notary, submission);
  fs.mkdirSync(dir, { mode: 0o700 });
  const hashes = {};
  function add(name, file) {
    assert(fs.lstatSync(file).isFile());
    const bytes = fs.readFileSync(file);
    hashes[name] = sha(bytes);
    seal(name, bytes);
  }
  add(immutable, immutable);
  assert.equal(sha(fs.readFileSync(release)), hashes[immutable]);
  for (const [group, allowed] of Object.entries(groups)) {
    if (group === 'cef-runtime' && env.CHECKPOINT_CEF !== 'true') continue;
    if (group.startsWith('language-packs') && env.CHECKPOINT_LANGUAGES !== 'true') continue;
    const source = location(group);
    if (!fs.existsSync(source)) continue;
    assert(fs.lstatSync(source).isDirectory());
    for (const file of fs.readdirSync(source).filter(f => allowed.test(f))) {
      add(group + '/' + file, path.join(source, file));
    }
  }
  if (env.CHECKPOINT_CEF === 'true') {
    // publish-cef-runtime.sh needs the original reuse decision. A pin alone
    // would send a previously published pack down the missing-upload path.
    const cef = location('cef-runtime');
    const pin = JSON.parse(fs.readFileSync(path.join(cef, 'cef-runtime.json')));
    assert.match(pin.key, /^[0-9a-f]{16}$/);
    if (hashes['cef-runtime/reused']) {
      assert.equal(hashes['cef-runtime/reused'], sha(pin.key + '\n'));
    } else {
      assert.match(pin.sha256, /^[a-f0-9]{64}$/);
      assert.equal(hashes['cef-runtime/cef-runtime-' + pin.key + '.tar.xz'], pin.sha256);
    }
  }
  validate({ notary, hashes });
  seal('index', Buffer.from(JSON.stringify({ notary, hashes })));
  console.log('Sealed notarized ' + variant + ' build ' + build + ', submission ' + notary + ', SHA-256 ' + hashes[immutable]);
  fs.appendFileSync(env.GITHUB_OUTPUT, 'sealed=true\n');
}
function native(command, ...args) {
  return execFileSync('/usr/bin/' + command, args, { encoding: 'utf8', timeout: 120000,
    env: { PATH: '/usr/bin:/bin:/usr/sbin:/sbin', HOME: env.HOME, TMPDIR: root } }).trim();
}
function restore() {
  assert(Number.isSafeInteger(attempt) && attempt > 1);
  const index = JSON.parse(open('index'));
  validate(index);
  const stage = fs.mkdtempSync(path.join(root, 'restore-nightly-'));
  for (const [name, digest] of Object.entries(index.hashes)) {
    const bytes = open(name);
    assert.equal(sha(bytes), digest);
    const file = path.join(stage, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, bytes, { flag: 'wx', mode: 0o600 });
  }
  const dmg = path.join(stage, immutable);
  const mount = path.join(stage, 'volume');
  const app = path.join(stage, appName);
  const requirement = 'anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "' + team + '"';
  native('codesign', '--verify', '--strict', '-R', '=' + requirement, dmg);
  native('xcrun', 'stapler', 'validate', dmg);
  fs.mkdirSync(mount);
  native('hdiutil', 'attach', '-readonly', '-nobrowse', '-noautoopen', '-mountpoint', mount, dmg);
  try {
    const original = path.join(mount, appName);
    assert(fs.lstatSync(original).isDirectory());
    native('ditto', original, app);
  } finally {
    native('hdiutil', 'detach', mount);
  }
  native('codesign', '--verify', '--deep', '--strict', '-R', '=' + requirement, app);
  native('xcrun', 'stapler', 'validate', app);
  const info = path.join(app, 'Contents/Info.plist');
  const read = key => native('plutil', '-extract', key, 'raw', '-o', '-', info);
  assert.equal(read('CFBundleIdentifier'), env.CHANNEL_BUNDLE_ID);
  assert.equal(read('CFBundleVersion'), build);
  assert.equal(read('CFBundleShortVersionString'), env.NIGHTLY_MARKETING_VERSION);
  assert.equal(read('CMUXCommit'), env.BUILD_SHA.slice(0, 7));
  const actualArchs = native('lipo', '-archs', path.join(app, 'Contents/MacOS', read('CFBundleExecutable')))
    .split(/\s+/).filter(Boolean).sort().join(' ');
  assert.equal(actualArchs, VARIANT_ARCHS[variant]);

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

  // Commit only after every file authenticates and both tickets verify.
  // Installation errors stop this attempt, never mix fresh and restored inputs.
  for (const group of ['remote-daemon-assets', 'cef-runtime', 'language-packs']) {
    const from = path.join(stage, group);
    if (!fs.existsSync(from)) continue;
    installDir(from, location(group));
  }
  for (const name of [release, immutable]) fs.copyFileSync(dmg, name, fs.constants.COPYFILE_EXCL);
  fs.appendFileSync(env.GITHUB_ENV, 'CHANNEL_APP_PATH=' + app + '\n');
  fs.appendFileSync(env.GITHUB_OUTPUT, 'restored=true\n');
  console.log('Restored notarized ' + variant + ' build ' + build + ', submission ' + index.notary + ', SHA-256 ' + index.hashes[immutable]);
}
if (mode === 'save') save();
else if (mode === 'restore') restore();
else throw new Error('Expected save or restore');
