// Pre-sign unsigned Release .app checkpoint for arm64, x86_64, and universal.
// save-compiled / restore-compiled preserve the unsigned build before helper
// installation on a same-run retry. The later save / restore pair carries
// the stripped, unsigned cmux.app bundle + remote-daemon-assets
// right BEFORE `Prepare public app permissions` -> `Import signing cert` ->
// `Codesign app` -> `Notarize app`.
//
// Artifacts and R2 objects in this repo may be publicly readable, so only
// AES-256-GCM authenticated ciphertext bound to the exact (commit SHA, variant,
// input digest) identity is ever uploaded or trusted on restore.
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const http = require('node:http');
const https = require('node:https');
const { execFileSync } = require('node:child_process');
const { strict: assert } = require('node:assert');
const { pipeline } = require('node:stream/promises');

// The earlier, pre-installer snapshot is never a valid input to signing.
const compiled = ['save-compiled', 'restore-compiled'].includes(process.argv[2]);
const SCHEMA = compiled ? 'release-compiled-v1' : 'release-presign-v1';
const SCHEMA_UNIVERSAL_COMPILED = 'release-presign-universal-v1';
const stageName = compiled ? 'pre-install' : 'pre-sign';
const THIN_UNIVERSAL_SCRIPT = path.resolve(__dirname, '../thin-universal-release-app.sh');
const BUNDLE_ID = 'com.cmuxterm.app';
const APP_NAME = 'cmux.app';
const APP_REL = path.join('build-universal', 'Build', 'Products', 'Release', APP_NAME);
const DAEMON_DIR = 'remote-daemon-assets';
const DAEMON_ALLOWED = /^cmuxd-remote-[\w.-]+$/;
const VARIANT_ARCHS = {
  arm64: 'arm64',
  x86_64: 'x86_64',
  universal: 'arm64 x86_64',
};
const MAX_ARCHIVE_BYTES = 3 * 1024 * 1024 * 1024;
const MAX_INDEX_BYTES = 1024 * 1024;

process.umask(0o077);

function shaHex(data) {
  return crypto.createHash('sha256').update(data).digest('hex');
}

async function shaFile(filePath) {
  const hash = crypto.createHash('sha256');
  let bytes = 0;
  await new Promise((resolve, reject) => {
    const stream = fs.createReadStream(filePath);
    stream.on('data', (chunk) => {
      bytes += chunk.length;
      hash.update(chunk);
    });
    stream.on('error', reject);
    stream.on('end', resolve);
  });
  return { sha256: hash.digest('hex'), bytes };
}

function appendFileLines(filePath, lines) {
  if (!filePath) return;
  fs.appendFileSync(filePath, lines.map((line) => `${line}\n`).join(''));
}

function writeOutputs(outputPath, map) {
  const lines = Object.entries(map).map(([k, v]) => `${k}=${v}`);
  appendFileLines(outputPath, lines);
}

function existsEntry(p) {
  try {
    fs.lstatSync(p);
    return true;
  } catch (err) {
    if (err && err.code === 'ENOENT') return false;
    throw err;
  }
}

function rmForce(p) {
  if (!existsEntry(p)) return;
  const st = fs.lstatSync(p);
  if (st.isDirectory() && !st.isSymbolicLink()) {
    fs.rmSync(p, { recursive: true, force: true });
  } else {
    fs.unlinkSync(p);
  }
}

function installDir(src, dst) {
  fs.mkdirSync(path.dirname(dst), { recursive: true });
  rmForce(dst);
  try {
    fs.renameSync(src, dst);
  } catch (err) {
    if (!err || err.code !== 'EXDEV') throw err;
    const staging = `${dst}.staging-${process.pid}-${crypto.randomBytes(4).toString('hex')}`;
    rmForce(staging);
    try {
      fs.cpSync(src, staging, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true });
      fs.renameSync(staging, dst);
      fs.rmSync(src, { recursive: true, force: true });
    } catch (copyErr) {
      rmForce(staging);
      throw copyErr;
    }
  }
}

function sortWords(text) {
  return String(text || '').trim().split(/\s+/).filter(Boolean).sort().join(' ');
}

function runTool(exe, args, options = {}) {
  return execFileSync(exe, args, {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
    ...options,
    env: options.env || process.env,
  });
}

function resolveSdkMajor(env) {
  if (env.PRESIGN_SDK_MAJOR) {
    assert.match(env.PRESIGN_SDK_MAJOR, /^[0-9]+$/);
    return env.PRESIGN_SDK_MAJOR;
  }
  const raw = runTool('xcrun', ['--sdk', 'macosx', '--show-sdk-version']).trim();
  const major = raw.split('.')[0];
  assert.match(major, /^[0-9]+$/, `Unexpected macOS SDK version: ${raw}`);
  return major;
}

function sealBuffer(key, aad, bytes) {
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(Buffer.from(aad, 'utf8'));
  const ct1 = cipher.update(bytes);
  const ct2 = cipher.final();
  const tag = cipher.getAuthTag();
  return Buffer.concat([iv, ct1, ct2, tag]);
}

function openBuffer(key, aad, data) {
  assert(Buffer.isBuffer(data) && data.length >= 28, 'Ciphertext too short');
  const iv = data.subarray(0, 12);
  const tag = data.subarray(data.length - 16);
  const body = data.subarray(12, data.length - 16);
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, iv);
  decipher.setAAD(Buffer.from(aad, 'utf8'));
  decipher.setAuthTag(tag);
  const p1 = decipher.update(body);
  const p2 = decipher.final();
  return Buffer.concat([p1, p2]);
}

async function sealFileStream(key, aad, srcPath, dstPath) {
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(Buffer.from(aad, 'utf8'));
  const fd = fs.openSync(dstPath, 'wx', 0o600);
  fs.writeSync(fd, iv);
  fs.closeSync(fd);
  await pipeline(
    fs.createReadStream(srcPath),
    cipher,
    fs.createWriteStream(dstPath, { flags: 'a', mode: 0o600 }),
  );
  fs.appendFileSync(dstPath, cipher.getAuthTag());
}

async function openFileStream(key, aad, srcPath, dstPath) {
  const st = fs.lstatSync(srcPath);
  assert(st.isFile(), 'Encrypted checkpoint archive must be a regular file');
  assert(st.size >= 28, 'Encrypted checkpoint archive is truncated');
  const fd = fs.openSync(srcPath, 'r');
  const iv = Buffer.alloc(12);
  const tag = Buffer.alloc(16);
  try {
    assert.equal(fs.readSync(fd, iv, 0, 12, 0), 12);
    assert.equal(fs.readSync(fd, tag, 0, 16, st.size - 16), 16);
  } finally {
    fs.closeSync(fd);
  }
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, iv);
  decipher.setAAD(Buffer.from(aad, 'utf8'));
  decipher.setAuthTag(tag);

  const hash = crypto.createHash('sha256');
  let bytes = 0;
  const out = fs.createWriteStream(dstPath, { flags: 'wx', mode: 0o600 });
  const bodyEnd = st.size - 17;
  try {
    if (bodyEnd >= 12) {
      await new Promise((resolve, reject) => {
        const readStream = fs.createReadStream(srcPath, { start: 12, end: bodyEnd });
        readStream.on('error', reject);
        out.on('error', reject);
        readStream.on('data', (chunk) => {
          try {
            const plain = decipher.update(chunk);
            if (plain.length > 0) {
              bytes += plain.length;
              hash.update(plain);
              if (!out.write(plain)) {
                readStream.pause();
                out.once('drain', () => readStream.resume());
              }
            }
          } catch (err) {
            readStream.destroy(err);
          }
        });
        readStream.on('end', () => {
          try {
            const finalBuf = decipher.final();
            if (finalBuf.length > 0) {
              bytes += finalBuf.length;
              hash.update(finalBuf);
              out.write(finalBuf);
            }
            out.end(resolve);
          } catch (err) {
            reject(err);
          }
        });
      });
    } else {
      const finalBuf = decipher.final();
      if (finalBuf.length > 0) {
        bytes += finalBuf.length;
        hash.update(finalBuf);
        out.write(finalBuf);
      }
      await new Promise((resolve, reject) => {
        out.on('error', reject);
        out.end(resolve);
      });
    }
  } catch (err) {
    out.destroy();
    rmForce(dstPath);
    throw err;
  }
  return { sha256: hash.digest('hex'), bytes };
}

// --- AWS SigV4 S3/R2 client (stdlib only, no redirects) ---

function hmac(key, data) {
  return crypto.createHmac('sha256', key).update(data).digest();
}

function encodeS3Path(bucket, objectKey) {
  const segments = [bucket, ...objectKey.split('/')].map((s) =>
    encodeURIComponent(s).replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase()),
  );
  return '/' + segments.join('/');
}

function buildSigV4Headers({ method, endpointUrl, bucket, objectKey, accessKey, secretKey, payloadSha256, contentLength, contentType }) {
  const url = new URL(endpointUrl);
  const now = new Date();
  const amzDate = now.toISOString().replace(/[:-]|\.\d{3}/g, '');
  const dateStamp = amzDate.slice(0, 8);
  const region = 'auto';
  const service = 's3';
  const canonicalUri = encodeS3Path(bucket, objectKey);
  const host = url.host;

  const headers = {
    host,
    'x-amz-content-sha256': payloadSha256,
    'x-amz-date': amzDate,
  };
  if (contentType) headers['content-type'] = contentType;
  if (contentLength !== undefined) headers['content-length'] = String(contentLength);

  const signedHeaderNames = Object.keys(headers).sort();
  const canonicalHeaders = signedHeaderNames.map((k) => `${k}:${headers[k]}\n`).join('');
  const signedHeaders = signedHeaderNames.join(';');
  const canonicalRequest = [
    method,
    canonicalUri,
    '',
    canonicalHeaders,
    signedHeaders,
    payloadSha256,
  ].join('\n');

  const credentialScope = `${dateStamp}/${region}/${service}/aws4_request`;
  const stringToSign = [
    'AWS4-HMAC-SHA256',
    amzDate,
    credentialScope,
    shaHex(Buffer.from(canonicalRequest, 'utf8')),
  ].join('\n');

  const kDate = hmac('AWS4' + secretKey, dateStamp);
  const kRegion = hmac(kDate, region);
  const kService = hmac(kRegion, service);
  const kSigning = hmac(kService, 'aws4_request');
  const signature = crypto.createHmac('sha256', kSigning).update(stringToSign).digest('hex');

  headers.authorization =
    `AWS4-HMAC-SHA256 Credential=${accessKey}/${credentialScope}, ` +
    `SignedHeaders=${signedHeaders}, Signature=${signature}`;

  return { url, canonicalUri, headers };
}

function dstPathSafe(p) {
  rmForce(p);
  return p;
}

function r2Request({ method, endpointUrl, bucket, objectKey, accessKey, secretKey, bodyFile, bodyBuffer, dstFile, maxBytes, timeoutMs = 120000 }) {
  return new Promise((resolve, reject) => {
    const start = async () => {
      let payloadSha256 = shaHex(Buffer.alloc(0));
      let contentLength;
      if (bodyBuffer) {
        payloadSha256 = shaHex(bodyBuffer);
        contentLength = bodyBuffer.length;
      } else if (bodyFile) {
        const info = await shaFile(bodyFile);
        payloadSha256 = info.sha256;
        contentLength = info.bytes;
      }
      const { url, canonicalUri, headers } = buildSigV4Headers({
        method,
        endpointUrl,
        bucket,
        objectKey,
        accessKey,
        secretKey,
        payloadSha256,
        contentLength,
        contentType: method === 'PUT' ? 'application/octet-stream' : undefined,
      });

      const transport = url.protocol === 'http:' ? http : https;
      const req = transport.request(
        {
          protocol: url.protocol,
          hostname: url.hostname,
          port: url.port || (url.protocol === 'http:' ? 80 : 443),
          method,
          path: canonicalUri,
          headers,
          timeout: timeoutMs,
        },
        (res) => {
          const status = res.statusCode || 0;
          if (status >= 300 && status < 400) {
            res.resume();
            return reject(new Error(`Refusing redirect (${status}) on signed R2 request`));
          }
          if (status === 404 && (method === 'GET' || method === 'HEAD')) {
            res.resume();
            return resolve({ status: 404, buffer: null });
          }
          if (status < 200 || status >= 300) {
            const chunks = [];
            let errLen = 0;
            res.on('data', (c) => {
              if (errLen < 2048) {
                chunks.push(c);
                errLen += c.length;
              }
            });
            res.on('end', () => {
              const err = new Error(`R2 ${method} ${objectKey} failed: HTTP ${status} ${Buffer.concat(chunks).toString('utf8').slice(0, 300)}`);
              err.statusCode = status;
              reject(err);
            });
            return;
          }
          if (dstFile) {
            let received = 0;
            const out = fs.createWriteStream(dstPathSafe(dstFile), { flags: 'wx', mode: 0o600 });
            res.on('data', (chunk) => {
              received += chunk.length;
              if (maxBytes && received > maxBytes) {
                res.destroy(new Error(`R2 object ${objectKey} exceeds size limit (${maxBytes})`));
              }
            });
            pipeline(res, out)
              .then(() => resolve({ status, bytes: received }))
              .catch((e) => {
                rmForce(dstFile);
                reject(e);
              });
          } else {
            const chunks = [];
            let received = 0;
            res.on('data', (chunk) => {
              received += chunk.length;
              if (maxBytes && received > maxBytes) {
                res.destroy(new Error(`R2 object ${objectKey} exceeds size limit (${maxBytes})`));
                return;
              }
              chunks.push(chunk);
            });
            res.on('error', reject);
            res.on('end', () => resolve({ status, buffer: Buffer.concat(chunks) }));
          }
        },
      );
      req.on('timeout', () => req.destroy(new Error(`R2 ${method} ${objectKey} timed out`)));
      req.on('error', reject);

      if (bodyBuffer) {
        req.end(bodyBuffer);
      } else if (bodyFile) {
        const rs = fs.createReadStream(bodyFile);
        rs.on('error', (e) => req.destroy(e));
        rs.pipe(req);
      } else {
        req.end();
      }
    };
    start().catch(reject);
  });
}

async function withRetries(fn, attempts = 3) {
  let lastErr;
  for (let i = 1; i <= attempts; i++) {
    try {
      return await fn();
    } catch (err) {
      lastErr = err;
      const status = err && err.statusCode;
      const retryable = !status || status >= 500 || status === 429;
      if (!retryable || i === attempts) throw err;
      await new Promise((r) => setTimeout(r, i * 250));
    }
  }
  throw lastErr;
}

function validateTarEntries(tarPath) {
  const raw = runTool('tar', ['-tzf', tarPath]);
  const lines = raw.split(/\r?\n/).filter(Boolean);
  assert(lines.length > 0, 'Pre-sign checkpoint archive is empty');
  let sawApp = false;
  let sawDaemon = false;
  for (const rawEntry of lines) {
    const entry = rawEntry.replace(/^\.\//, '');
    assert(!entry.startsWith('/'), `Absolute path in checkpoint archive: ${rawEntry}`);
    const parts = entry.split('/');
    assert(!parts.includes('..'), `Parent traversal in checkpoint archive: ${rawEntry}`);
    const top = parts[0];
    if (top === APP_NAME) sawApp = true;
    else if (top === DAEMON_DIR) sawDaemon = true;
    else throw new Error(`Unexpected top-level entry in checkpoint archive: ${rawEntry}`);
  }
  assert(sawApp, 'Checkpoint archive missing cmux.app');
  assert(sawDaemon, 'Checkpoint archive missing remote-daemon-assets');
}

function verifyNoEscapingSymlinks(rootDir, allowSymlinks) {
  const realRoot = fs.realpathSync(rootDir);
  // A macOS runner temp path may start with /var, a symlink to /private/var.
  const stack = [realRoot];
  while (stack.length > 0) {
    const cur = stack.pop();
    for (const entry of fs.readdirSync(cur, { withFileTypes: true })) {
      const full = path.join(cur, entry.name);
      const st = fs.lstatSync(full);
      if (st.isSymbolicLink()) {
        assert(allowSymlinks, `Unexpected symlink in ${rootDir}: ${full}`);
        const target = fs.readlinkSync(full);
        assert(!path.isAbsolute(target), `Absolute symlink in checkpoint bundle: ${full} -> ${target}`);
        const resolved = path.resolve(path.dirname(full), target);
        assert(
          resolved === realRoot || resolved.startsWith(realRoot + path.sep),
          `Symlink escapes bundle root: ${full} -> ${target}`,
        );
      } else if (st.isDirectory()) {
        stack.push(full);
      } else {
        assert(st.isFile(), `Unsupported file type in checkpoint bundle: ${full}`);
      }
    }
  }
}

function resolveTool(envKey, fallback) {
  const override = process.env[envKey];
  return override && override.trim() ? override.trim() : fallback;
}

async function verifyUnsignedAppAndDaemons(appDir, daemonDir, variant, expectedManifest = null) {
  assert(existsEntry(appDir) && fs.lstatSync(appDir).isDirectory() && !fs.lstatSync(appDir).isSymbolicLink(),
    `Expected unsigned app directory at ${appDir}`);
  const contentsDir = path.join(appDir, 'Contents');
  assert(existsEntry(contentsDir) && fs.lstatSync(contentsDir).isDirectory() && !fs.lstatSync(contentsDir).isSymbolicLink(),
    `Missing Contents directory in ${appDir}`);
  assert(!existsEntry(path.join(contentsDir, '_CodeSignature')),
    `Pre-sign checkpoint must be unsigned (found _CodeSignature in ${appDir})`);

  const plutil = resolveTool('CMUX_PLUTIL_TOOL', 'plutil');
  const lipo = resolveTool('CMUX_LIPO_TOOL', '/usr/bin/lipo');

  const plistPath = path.join(contentsDir, 'Info.plist');
  assert(existsEntry(plistPath) && fs.lstatSync(plistPath).isFile(), `Missing Info.plist in ${appDir}`);
  const appBundleId = runTool(plutil, ['-extract', 'CFBundleIdentifier', 'raw', '-o', '-', plistPath]).trim();
  assert.equal(appBundleId, BUNDLE_ID, `Unexpected bundle identifier: ${appBundleId}`);
  const executable = runTool(plutil, ['-extract', 'CFBundleExecutable', 'raw', '-o', '-', plistPath]).trim();
  assert.match(executable, /^[A-Za-z0-9._ -]+$/, `Unexpected CFBundleExecutable: ${executable}`);
  const appBinPath = path.join(contentsDir, 'MacOS', executable);
  assert(existsEntry(appBinPath) && fs.lstatSync(appBinPath).isFile(), `Missing app executable: ${appBinPath}`);

  const actualArchs = sortWords(runTool(lipo, ['-archs', appBinPath]));
  const expectedArchs = sortWords(VARIANT_ARCHS[variant]);
  assert.equal(actualArchs, expectedArchs, `Arch mismatch for ${variant}: got "${actualArchs}", want "${expectedArchs}"`);

  const infoPlistSha256 = (await shaFile(plistPath)).sha256;
  const appExecutableSha256 = (await shaFile(appBinPath)).sha256;

  assert(existsEntry(daemonDir) && fs.lstatSync(daemonDir).isDirectory() && !fs.lstatSync(daemonDir).isSymbolicLink(),
    `Expected directory ${daemonDir}`);
  const daemonFiles = {};
  for (const name of fs.readdirSync(daemonDir).sort()) {
    assert(DAEMON_ALLOWED.test(name), `Unexpected remote-daemon-assets file: ${name}`);
    const full = path.join(daemonDir, name);
    assert(fs.lstatSync(full).isFile(), `remote-daemon-assets entry is not a regular file: ${name}`);
    daemonFiles[name] = (await shaFile(full)).sha256;
  }
  assert(Object.keys(daemonFiles).length > 0, 'remote-daemon-assets is empty');

  if (expectedManifest) {
    assert.equal(infoPlistSha256, expectedManifest.infoPlistSha256, 'Info.plist SHA-256 mismatch');
    assert.equal(appExecutableSha256, expectedManifest.appExecutableSha256, 'App executable SHA-256 mismatch');
    assert.deepEqual(daemonFiles, expectedManifest.remoteDaemonFiles, 'remote-daemon-assets digest mismatch');
  }

  return { infoPlistSha256, appExecutableSha256, remoteDaemonFiles: daemonFiles, executable };
}

function validateManifest(manifest, expected) {
  assert(manifest && typeof manifest === 'object', 'Invalid manifest JSON');
  assert.equal(manifest.schema, expected.schema || SCHEMA);
  assert.equal(manifest.sha, expected.sha);
  assert.equal(manifest.variant, expected.variant);
  assert.equal(manifest.archs, expected.archs);
  assert.equal(manifest.inputDigest, expected.inputDigest);
  assert.equal(manifest.archiveFormat, 'tar.gz');
  assert.match(String(manifest.archiveSha256 || ''), /^[a-f0-9]{64}$/);
  assert(Number.isInteger(manifest.archiveBytes) && manifest.archiveBytes > 0 && manifest.archiveBytes <= MAX_ARCHIVE_BYTES,
    `Invalid archiveBytes: ${manifest.archiveBytes}`);
  assert.match(String(manifest.appExecutableSha256 || ''), /^[a-f0-9]{64}$/);
  assert.match(String(manifest.infoPlistSha256 || ''), /^[a-f0-9]{64}$/);
  assert(typeof manifest.cmuxTuiArm64Only === 'boolean');
  assert(manifest.remoteDaemonFiles && typeof manifest.remoteDaemonFiles === 'object');
  const names = Object.keys(manifest.remoteDaemonFiles);
  assert(names.length > 0, 'Manifest remoteDaemonFiles is empty');
  for (const name of names) {
    assert(DAEMON_ALLOWED.test(name), `Invalid remoteDaemonFiles entry: ${name}`);
    assert.match(String(manifest.remoteDaemonFiles[name] || ''), /^[a-f0-9]{64}$/);
  }
}

function buildUniversalCompiledIdentity(env, sdkMajor) {
  const identityObj = {
    schema: SCHEMA_UNIVERSAL_COMPILED,
    repo: env.GITHUB_REPOSITORY,
    sha: env.GITHUB_SHA,
    variant: 'universal',
    archs: VARIANT_ARCHS.universal,
    bundle: BUNDLE_ID,
    releaseTag: env.RELEASE_TAG || '',
    tuiCommit: env.CMUX_TUI_CLIENT_COMMIT || '',
    tuiKey: env.CMUX_TUI_CLIENT_KEY || '',
    sdkMajor,
  };
  const identity = JSON.stringify(identityObj);
  const inputDigest = shaHex(Buffer.from(identity, 'utf8'));
  const objectPrefix = `ci-tmp/${SCHEMA_UNIVERSAL_COMPILED}/${env.GITHUB_SHA}/universal/${inputDigest}`;
  return { identity, inputDigest, objectPrefix, schema: SCHEMA_UNIVERSAL_COMPILED };
}

async function fetchCheckpointObjects({ r2Ready, r2Endpoint, r2Bucket, r2AccessKey, r2SecretKey, objectPrefix, localDir, storeDirOverride, work, dlName }) {
  if (r2Ready) {
    const idxRes = await withRetries(() => r2Request({
      method: 'GET',
      endpointUrl: r2Endpoint,
      bucket: r2Bucket,
      objectKey: `${objectPrefix}/index.bin`,
      accessKey: r2AccessKey,
      secretKey: r2SecretKey,
      maxBytes: MAX_INDEX_BYTES,
      timeoutMs: 60000,
    }));
    if (idxRes.status === 200 && idxRes.buffer) {
      const dlPath = path.join(work, dlName);
      const bunRes = await withRetries(() => r2Request({
        method: 'GET',
        endpointUrl: r2Endpoint,
        bucket: r2Bucket,
        objectKey: `${objectPrefix}/bundle.bin`,
        accessKey: r2AccessKey,
        secretKey: r2SecretKey,
        dstFile: dlPath,
        maxBytes: MAX_ARCHIVE_BYTES + 64,
        timeoutMs: 300000,
      }));
      if (bunRes.status === 200) {
        return { indexBuf: idxRes.buffer, bundleCipherPath: dlPath, source: 'r2' };
      }
    }
  }

  if (existsEntry(path.join(localDir, 'index.bin')) && existsEntry(path.join(localDir, 'bundle.bin'))) {
    return {
      indexBuf: fs.readFileSync(path.join(localDir, 'index.bin')),
      bundleCipherPath: path.join(localDir, 'bundle.bin'),
      source: storeDirOverride ? 'local' : 'artifact',
    };
  }

  return null;
}

// Only attempt 1 produces this artifact. A retry on another runner must see
// the same checkout, workflow, CI overlay, build tools and release inputs.
function compiledIdentity(env, variant, attempt, mode) {
  assert(mode === 'save' ? attempt === 1 : attempt > 1);
  assert.equal(runTool('git', ['rev-parse', 'HEAD']).trim(), env.GITHUB_SHA);
  if (env.PREPARE_SHA) assert.equal(env.PREPARE_SHA, env.GITHUB_SHA);
  const workflow = '.github/workflows/release.yml';
  const blob = runTool('git', ['rev-parse', `HEAD:${workflow}`]).trim();
  assert.equal(runTool('git', ['hash-object', workflow]).trim(), blob);
  assert.equal(sortWords(env.NIGHTLY_COMPILE_ARCHS), VARIANT_ARCHS[variant]);
  assert.match(env.CI_INFRA_REF || '', /^([0-9a-f]{40})?$/);
  assert.match(env.CMUX_TUI_CLIENT_COMMIT || '', /^[0-9a-f]{40}$/);
  assert(env.CMUX_TUI_CLIENT_KEY);
  const version = (tool, args, options) => {
    const value = runTool(tool, args, options).trim();
    assert(value, `Missing version for ${tool}`);
    return value;
  };
  return {
    runId: env.GITHUB_RUN_ID,
    producerAttempt: 1,
    job: env.GITHUB_JOB,
    workflow: env.GITHUB_WORKFLOW_REF,
    workflowBlob: blob,
    event: env.GITHUB_EVENT_NAME,
    ciInfra: env.CI_INFRA_REF || '',
    draft: env.PREPARE_DRAFT || '',
    xcode: version('xcrun', ['xcodebuild', '-version']),
    sdk: version('xcrun', ['--sdk', 'macosx', '--show-sdk-version']),
    sdkBuild: version('xcrun', ['--sdk', 'macosx', '--show-sdk-build-version']),
    go: version('go', ['env', 'GOVERSION']),
    rust: version('rustc', ['-Vv'], { cwd: 'cmux-tui' }),
    cargo: version('cargo', ['-V'], { cwd: 'cmux-tui' }),
    zig: env.CMUX_VT_ZIG ? version(env.CMUX_VT_ZIG, ['version']) : '',
    node: process.version,
    bun: version('bun', ['--version']),
  };
}

async function main() {
  const env = process.env;
  const mode = compiled ? process.argv[2].split('-')[0] : process.argv[2];
  assert(mode === 'save' || mode === 'restore' || mode === 'probe',
    `Usage: ${path.basename(process.argv[1])} <save|restore|probe|save-compiled|restore-compiled>`);

  const scope = compiled ? 'variant' : ((env.PRESIGN_SCOPE || 'variant').trim() || 'variant');
  assert(scope === 'variant' || scope === 'universal-compiled', `Unsupported PRESIGN_SCOPE: ${scope}`);

  const resumeFrom = (env.RESUME_FROM || 'auto').trim() || 'auto';
  assert(resumeFrom === 'auto' || resumeFrom === 'sign' || resumeFrom === 'compile',
    `Unsupported RESUME_FROM: ${resumeFrom}`);

  const compiledInThisRun = env.COMPILED_IN_THIS_RUN === '1';
  const expectedUniversalArchiveSha256 = (env.EXPECTED_UNIVERSAL_ARCHIVE_SHA256 || '').trim();
  if (expectedUniversalArchiveSha256) {
    assert.match(expectedUniversalArchiveSha256, /^[a-f0-9]{64}$/,
      `Invalid EXPECTED_UNIVERSAL_ARCHIVE_SHA256: ${expectedUniversalArchiveSha256}`);
  }

  // A completed universal producer is a required dependency, not a cache hint.
  const requireUniversalHandoff = mode === 'restore' && !compiled && compiledInThisRun;
  if (requireUniversalHandoff) {
    assert(expectedUniversalArchiveSha256, 'Universal release handoff requires the producer archive digest');
  }

  const secret = env.CHECKPOINT_KEY || '';
  const r2Endpoint = env.PRESIGN_R2_ENDPOINT || env.R2_ENDPOINT || '';
  const r2Bucket = env.R2_BUCKET || 'cmux-binaries';
  const r2AccessKey = env.AWS_ACCESS_KEY_ID || '';
  const r2SecretKey = env.AWS_SECRET_ACCESS_KEY || '';
  const profileB64 = env.APPLE_RELEASE_PROVISIONING_PROFILE_BASE64 || '';
  const storeDirOverride = compiled ? '' : env.PRESIGN_STORE_DIR || '';
  const outputPath = env.GITHUB_OUTPUT || '';
  const envFilePath = env.GITHUB_ENV || '';

  // Scrub every credential before running any child process.
  delete env.CHECKPOINT_KEY;
  delete env.AWS_ACCESS_KEY_ID;
  delete env.AWS_SECRET_ACCESS_KEY;
  delete env.APPLE_RELEASE_PROVISIONING_PROFILE_BASE64;

  if (compiled) assert.equal(resumeFrom, 'auto');

  if (mode === 'restore' && resumeFrom === 'compile' && !compiledInThisRun) {
    console.log('Pre-sign checkpoint restore skipped (resume_from=compile).');
    writeOutputs(outputPath, { restored: 'false', reason: 'forced_compile' });
    return;
  }

  if (!secret) {
    if (mode === 'restore' && (resumeFrom === 'sign' || requireUniversalHandoff)) {
      console.error('::error::Required pre-sign checkpoint cannot be restored: CHECKPOINT_KEY is unset.');
      process.exit(1);
    }
    console.log(`No key for ${stageName} checkpoint. Proceeding with normal release build.`);
    if (mode === 'restore') writeOutputs(outputPath, { restored: 'false', reason: 'no_key' });
    if (mode === 'probe') writeOutputs(outputPath, { hit: 'false', reason: 'no_key' });
    return;
  }
  if (!/^[a-f0-9]{64}$/i.test(secret)) throw new Error('Invalid CHECKPOINT_KEY format');
  const key = Buffer.from(secret, 'hex');

  assert.equal(env.GITHUB_REPOSITORY, 'manaflow-ai/cmux');
  assert(env.GITHUB_EVENT_NAME === 'push' || env.GITHUB_EVENT_NAME === 'workflow_dispatch');
  if (scope === 'universal-compiled') {
    assert(
      env.GITHUB_JOB === 'build-universal' ||
      env.GITHUB_JOB === 'build-sign-notarize' ||
      env.GITHUB_JOB === 'build-sign-notarize-blacksmith',
      `Unexpected GITHUB_JOB for universal-compiled scope: ${env.GITHUB_JOB}`,
    );
  } else {
    assert(env.GITHUB_JOB === 'build-sign-notarize' || env.GITHUB_JOB === 'build-sign-notarize-blacksmith');
  }
  assert.equal(env.GITHUB_WORKFLOW_SHA, env.GITHUB_SHA);
  assert.match(env.GITHUB_RUN_ID || '', /^[1-9][0-9]*$/);
  assert.match(env.GITHUB_SHA || '', /^[0-9a-f]{40}$/);
  assert(env.GITHUB_REF && env.GITHUB_REF.startsWith('refs/'));
  assert.equal(env.GITHUB_WORKFLOW_REF, `manaflow-ai/cmux/.github/workflows/release.yml@${env.GITHUB_REF}`);

  if (compiled) assert.match(env.GITHUB_RUN_ATTEMPT || '', /^[1-9][0-9]*$/);
  const attempt = Number(env.GITHUB_RUN_ATTEMPT || '1');
  assert(Number.isInteger(attempt) && attempt >= 1, `Invalid GITHUB_RUN_ATTEMPT: ${env.GITHUB_RUN_ATTEMPT}`);
  const root = env.RUNNER_TEMP;
  assert(root && fs.existsSync(root), 'RUNNER_TEMP must exist');

  const variant = env.RELEASE_VARIANT;
  assert(Object.prototype.hasOwnProperty.call(VARIANT_ARCHS, variant), `Unsupported variant: ${variant}`);

  const sdkMajor = resolveSdkMajor(env);
  const profileSha256 = profileB64 ? shaHex(Buffer.from(profileB64, 'utf8')) : '';
  const r2Ready = !compiled && Boolean(r2Endpoint && r2AccessKey && r2SecretKey && !storeDirOverride);

  const universalIdent = buildUniversalCompiledIdentity(env, sdkMajor);
  const universalArtifactDir = path.join(root, `release-presign-universal-${attempt}`);
  const universalLocalDir = storeDirOverride
    ? path.join(storeDirOverride, env.GITHUB_SHA, 'universal-compiled', universalIdent.inputDigest)
    : universalArtifactDir;

  const variantIdentityObj = {
    schema: SCHEMA,
    ...(compiled ? compiledIdentity(env, variant, attempt, mode) : {}),
    repo: env.GITHUB_REPOSITORY,
    sha: env.GITHUB_SHA,
    variant,
    archs: VARIANT_ARCHS[variant],
    bundle: BUNDLE_ID,
    releaseTag: env.RELEASE_TAG || '',
    tuiCommit: env.CMUX_TUI_CLIENT_COMMIT || '',
    tuiKey: env.CMUX_TUI_CLIENT_KEY || '',
    sparkleKeySha256: shaHex(Buffer.from(env.SPARKLE_PUBLIC_KEY || '', 'utf8')),
    profileSha256,
    sdkMajor,
  };
  const variantIdentity = JSON.stringify(variantIdentityObj);
  const variantInputDigest = shaHex(Buffer.from(variantIdentity, 'utf8'));
  const variantObjectPrefix = `ci-tmp/${SCHEMA}/${env.GITHUB_SHA}/${variant}/${variantInputDigest}`;
  const variantArtifactDir = path.join(root, compiled
    ? `release-compiled-${env.GITHUB_RUN_ID}-${variant}-${attempt}`
    : `release-presign-ckpt-${variant}-${attempt}`);
  const variantLocalDir = storeDirOverride
    ? path.join(storeDirOverride, env.GITHUB_SHA, variant, variantInputDigest)
    : variantArtifactDir;

  if (mode === 'probe') {
    assert.equal(scope, 'universal-compiled', 'probe mode requires PRESIGN_SCOPE=universal-compiled');
    assert.equal(variant, 'universal', 'probe mode requires RELEASE_VARIANT=universal');
    try {
      let indexBuf = null;
      let backend = null;
      if (r2Ready) {
        const idxRes = await withRetries(() => r2Request({
          method: 'GET',
          endpointUrl: r2Endpoint,
          bucket: r2Bucket,
          objectKey: `${universalIdent.objectPrefix}/index.bin`,
          accessKey: r2AccessKey,
          secretKey: r2SecretKey,
          maxBytes: MAX_INDEX_BYTES,
          timeoutMs: 60000,
        }));
        if (idxRes.status === 200 && idxRes.buffer) {
          const headRes = await withRetries(() => r2Request({
            method: 'HEAD',
            endpointUrl: r2Endpoint,
            bucket: r2Bucket,
            objectKey: `${universalIdent.objectPrefix}/bundle.bin`,
            accessKey: r2AccessKey,
            secretKey: r2SecretKey,
            timeoutMs: 60000,
          }));
          if (headRes.status === 200) {
            indexBuf = idxRes.buffer;
            backend = 'r2';
          }
        }
      }
      if (!indexBuf && existsEntry(path.join(universalLocalDir, 'index.bin')) && existsEntry(path.join(universalLocalDir, 'bundle.bin'))) {
        indexBuf = fs.readFileSync(path.join(universalLocalDir, 'index.bin'));
        backend = storeDirOverride ? 'local' : 'artifact';
      }
      if (!indexBuf) {
        console.log(`No universal compiled checkpoint found for ${env.GITHUB_SHA.slice(0, 12)} (digest ${universalIdent.inputDigest.slice(0, 16)}); compiling universal.`);
        writeOutputs(outputPath, {
          hit: 'false',
          reason: 'miss',
          input_digest: universalIdent.inputDigest,
        });
        return;
      }
      const manifest = JSON.parse(openBuffer(key, `${universalIdent.identity}/index`, indexBuf).toString('utf8'));
      validateManifest(manifest, {
        schema: SCHEMA_UNIVERSAL_COMPILED,
        sha: env.GITHUB_SHA,
        variant: 'universal',
        archs: VARIANT_ARCHS.universal,
        inputDigest: universalIdent.inputDigest,
      });
      console.log(
        `Verified existing universal compiled checkpoint (${backend}, digest=${universalIdent.inputDigest.slice(0, 16)}, ` +
        `sha256=${manifest.archiveSha256.slice(0, 16)}). Skipping universal compile.`,
      );
      writeOutputs(outputPath, {
        hit: 'true',
        backend,
        input_digest: universalIdent.inputDigest,
        archive_sha256: manifest.archiveSha256,
      });
    } catch (err) {
      const detail = err && err.message ? err.message : String(err);
      console.warn(`::warning::Universal compiled checkpoint probe rejected (${detail}); compiling fresh universal.`);
      writeOutputs(outputPath, {
        hit: 'false',
        reason: 'invalid',
        input_digest: universalIdent.inputDigest,
      });
    }
    return;
  }

  const activeSchema = scope === 'universal-compiled' ? SCHEMA_UNIVERSAL_COMPILED : SCHEMA;
  const activeIdentity = scope === 'universal-compiled' ? universalIdent.identity : variantIdentity;
  const activeInputDigest = scope === 'universal-compiled' ? universalIdent.inputDigest : variantInputDigest;
  const activeObjectPrefix = scope === 'universal-compiled' ? universalIdent.objectPrefix : variantObjectPrefix;
  const activeLocalDir = scope === 'universal-compiled' ? universalLocalDir : variantLocalDir;

  if (mode === 'save') {
    if (scope === 'universal-compiled') {
      assert.equal(variant, 'universal', 'universal-compiled save requires RELEASE_VARIANT=universal');
    }
    const checked = await verifyUnsignedAppAndDaemons(APP_REL, DAEMON_DIR, variant);
    const work = fs.mkdtempSync(path.join(root, `presign-save-${variant}-`));
    try {
      const tarPath = path.join(work, 'bundle.tar.gz');
      runTool(
        'tar',
        [
          '-czf', tarPath,
          '-C', path.dirname(APP_REL), APP_NAME,
          '-C', process.cwd(), DAEMON_DIR,
        ],
        { env: { ...process.env, COPYFILE_DISABLE: '1' } },
      );
      const { sha256: archiveSha256, bytes: archiveBytes } = await shaFile(tarPath);
      assert(archiveBytes > 0 && archiveBytes <= MAX_ARCHIVE_BYTES, `Archive size out of range: ${archiveBytes}`);

      const manifest = {
        schema: activeSchema,
        sha: env.GITHUB_SHA,
        variant,
        archs: VARIANT_ARCHS[variant],
        inputDigest: activeInputDigest,
        archiveFormat: 'tar.gz',
        archiveSha256,
        archiveBytes,
        appExecutableSha256: checked.appExecutableSha256,
        infoPlistSha256: checked.infoPlistSha256,
        cmuxTuiArm64Only: env.CMUX_TUI_ARM64_ONLY === '1',
        remoteDaemonFiles: checked.remoteDaemonFiles,
        runId: env.GITHUB_RUN_ID,
        runAttempt: attempt,
      };
      const sealedIndex = sealBuffer(key, `${activeIdentity}/index`, Buffer.from(JSON.stringify(manifest), 'utf8'));
      const sealedBundlePath = path.join(work, 'bundle.bin');
      await sealFileStream(key, `${activeIdentity}/bundle:${archiveSha256}`, tarPath, sealedBundlePath);

      let backend;
      if (r2Ready) {
        // Upload bundle first and index second so a partial upload never looks complete.
        await withRetries(() => r2Request({
          method: 'PUT',
          endpointUrl: r2Endpoint,
          bucket: r2Bucket,
          objectKey: `${activeObjectPrefix}/bundle.bin`,
          accessKey: r2AccessKey,
          secretKey: r2SecretKey,
          bodyFile: sealedBundlePath,
          timeoutMs: 300000,
        }));
        await withRetries(() => r2Request({
          method: 'PUT',
          endpointUrl: r2Endpoint,
          bucket: r2Bucket,
          objectKey: `${activeObjectPrefix}/index.bin`,
          accessKey: r2AccessKey,
          secretKey: r2SecretKey,
          bodyBuffer: sealedIndex,
          timeoutMs: 60000,
        }));
        backend = 'r2';
      } else {
        rmForce(activeLocalDir);
        fs.mkdirSync(activeLocalDir, { recursive: true, mode: 0o700 });
        fs.writeFileSync(path.join(activeLocalDir, 'index.bin'), sealedIndex, { flag: 'wx', mode: 0o600 });
        installDir(sealedBundlePath, path.join(activeLocalDir, 'bundle.bin'));
        backend = storeDirOverride ? 'local' : 'artifact';
      }

      console.log(
        `Saved ${stageName} unsigned release checkpoint (${variant}, scope=${scope}, backend=${backend}, ` +
        `digest=${activeInputDigest.slice(0, 16)}, archive=${archiveBytes}B, sha256=${archiveSha256.slice(0, 16)}).`,
      );
      writeOutputs(outputPath, {
        saved: 'true',
        backend,
        input_digest: activeInputDigest,
        archive_sha256: archiveSha256,
      });
    } finally {
      fs.rmSync(work, { recursive: true, force: true });
    }
    return;
  }

  // mode === 'restore'
  const work = fs.mkdtempSync(path.join(root, `presign-restore-${variant}-`));
  try {
    let fetched = null;
    let restoreKind = null; // 'variant' | 'universal-compiled'

    // 1. Prefer an exact per-variant checkpoint when not forced to consume this run's fresh universal compile.
    if (!compiledInThisRun && resumeFrom !== 'compile') {
      const exact = await fetchCheckpointObjects({
        r2Ready,
        r2Endpoint,
        r2Bucket,
        r2AccessKey,
        r2SecretKey,
        objectPrefix: variantObjectPrefix,
        localDir: variantLocalDir,
        storeDirOverride,
        work,
        dlName: 'bundle-variant.bin',
      });
      if (exact) {
        fetched = exact;
        restoreKind = 'variant';
      }
    }

    // 2. Otherwise restore from the compiled universal checkpoint and thin in place for arm64 / x86_64.
    if (!fetched && !compiled) {
      const univ = await fetchCheckpointObjects({
        r2Ready,
        r2Endpoint,
        r2Bucket,
        r2AccessKey,
        r2SecretKey,
        objectPrefix: universalIdent.objectPrefix,
        localDir: universalLocalDir,
        storeDirOverride,
        work,
        dlName: 'bundle-universal.bin',
      });
      if (univ) {
        fetched = univ;
        restoreKind = 'universal-compiled';
      }
    }

    if (!fetched) {
      const msg = `No ${stageName} checkpoint found for ${env.GITHUB_SHA.slice(0, 12)}/${variant} (digest ${variantInputDigest.slice(0, 16)})`;
      if (resumeFrom === 'sign' || requireUniversalHandoff) {
        console.error(`::error::${msg}; refusing to compile independently of the required checkpoint.`);
        process.exit(1);
      }
      console.log(`${msg}; compiling normally.`);
      writeOutputs(outputPath, {
        restored: 'false',
        reason: 'miss',
        input_digest: variantInputDigest,
      });
      return;
    }

    const isUniversalHandoff = restoreKind === 'universal-compiled';
    const checkSchema = isUniversalHandoff ? SCHEMA_UNIVERSAL_COMPILED : SCHEMA;
    const checkIdentity = isUniversalHandoff ? universalIdent.identity : variantIdentity;
    const checkDigest = isUniversalHandoff ? universalIdent.inputDigest : variantInputDigest;
    const checkVariant = isUniversalHandoff ? 'universal' : variant;
    const checkArchs = VARIANT_ARCHS[checkVariant];

    const manifest = JSON.parse(openBuffer(key, `${checkIdentity}/index`, fetched.indexBuf).toString('utf8'));
    if (compiled) {
      assert.equal(manifest.runId, env.GITHUB_RUN_ID);
      assert.equal(manifest.runAttempt, 1);
      assert.equal(manifest.cmuxTuiArm64Only, false);
    }
    validateManifest(manifest, {
      schema: checkSchema,
      sha: env.GITHUB_SHA,
      variant: checkVariant,
      archs: checkArchs,
      inputDigest: checkDigest,
    });
    if (isUniversalHandoff && expectedUniversalArchiveSha256) {
      assert.equal(
        manifest.archiveSha256,
        expectedUniversalArchiveSha256,
        'Universal checkpoint archive SHA-256 does not match build-universal output',
      );
    }

    const tarPath = path.join(work, 'bundle.tar.gz');
    const { sha256: actualSha256, bytes: actualBytes } = await openFileStream(
      key,
      `${checkIdentity}/bundle:${manifest.archiveSha256}`,
      fetched.bundleCipherPath,
      tarPath,
    );
    assert.equal(actualSha256, manifest.archiveSha256, 'Decrypted archive SHA-256 mismatch');
    assert.equal(actualBytes, manifest.archiveBytes, 'Decrypted archive byte length mismatch');

    validateTarEntries(tarPath);
    const stage = path.join(work, 'stage');
    fs.mkdirSync(stage, { mode: 0o700 });
    runTool('tar', ['-xzf', tarPath, '-C', stage]);

    const stagedApp = path.join(stage, APP_NAME);
    const stagedDaemons = path.join(stage, DAEMON_DIR);
    verifyNoEscapingSymlinks(stagedApp, true);
    verifyNoEscapingSymlinks(stagedDaemons, false);
    const verified = await verifyUnsignedAppAndDaemons(stagedApp, stagedDaemons, checkVariant, manifest);

    let thinnedFrom = 'none';
    if (isUniversalHandoff && variant !== 'universal') {
      if (manifest.cmuxTuiArm64Only && variant === 'x86_64') {
        throw new Error('Refusing to derive x86_64 variant from an arm64-only cmux-tui universal bundle');
      }
      assert(existsEntry(THIN_UNIVERSAL_SCRIPT), `Missing thinning script: ${THIN_UNIVERSAL_SCRIPT}`);
      runTool('bash', [THIN_UNIVERSAL_SCRIPT, stagedApp, variant]);
      // Re-verify post-thin unsigned app executable arch and absence of _CodeSignature.
      assert(!existsEntry(path.join(stagedApp, 'Contents', '_CodeSignature')),
        `Unexpected _CodeSignature after thinning ${stagedApp}`);
      const lipo = resolveTool('CMUX_LIPO_TOOL', '/usr/bin/lipo');
      const thinnedArchs = sortWords(runTool(lipo, ['-archs', path.join(stagedApp, 'Contents', 'MacOS', verified.executable)]));
      assert.equal(
        thinnedArchs,
        sortWords(VARIANT_ARCHS[variant]),
        `Post-thin arch mismatch for ${variant}: got "${thinnedArchs}"`,
      );
      thinnedFrom = 'universal';
    }

    // Ensure build-universal is not a stale DerivedData symlink (prepare-release-app-modes.py
    // requires APP.resolve(strict=True) == APP.absolute()).
    if (existsEntry('build-universal') && fs.lstatSync('build-universal').isSymbolicLink()) {
      fs.unlinkSync('build-universal');
    }
    installDir(stagedApp, APP_REL);
    installDir(stagedDaemons, DAEMON_DIR);

    if (manifest.cmuxTuiArm64Only) {
      appendFileLines(envFilePath, ['CMUX_TUI_ARM64_ONLY=1']);
    }

    const reportedSource = isUniversalHandoff ? `${fetched.source}-universal-compiled` : fetched.source;
    const needsReleaseMetadata = isUniversalHandoff ? 'true' : 'false';
    console.log(
      `Restored verified ${stageName} unsigned release checkpoint (${variant}, source=${reportedSource}, ` +
      `thinned_from=${thinnedFrom}, digest=${checkDigest.slice(0, 16)}, sha256=${actualSha256.slice(0, 16)}). Skipping compile.`,
    );
    writeOutputs(outputPath, {
      restored: 'true',
      source: reportedSource,
      input_digest: checkDigest,
      archive_sha256: actualSha256,
      thinned_from: thinnedFrom,
      needs_release_metadata: needsReleaseMetadata,
    });
  } catch (err) {
    const detail = err && err.message ? err.message : String(err);
    if (resumeFrom === 'sign' || requireUniversalHandoff) {
      console.error(`::error::Pre-sign checkpoint verification failed (${variant}): ${detail}`);
      process.exit(1);
    }
    console.warn(`::warning::${stageName} checkpoint rejected (${variant}): ${detail}; falling back to fresh compile.`);
    writeOutputs(outputPath, {
      restored: 'false',
      reason: 'invalid',
      input_digest: variantInputDigest,
    });
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(err && err.stack ? err.stack : String(err));
  process.exit(1);
});
