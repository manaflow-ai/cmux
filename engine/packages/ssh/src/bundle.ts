// @effect-diagnostics nodeBuiltinImport:off - hashing a bundle tree and packing it with tar need
// synchronous fs walks and a direct tar child; the SSH side uses Effect ChildProcess.
/**
 * cmux copies its own engine bundle to an SSH host instead of downloading a release there.
 *
 * Flow (docs/ssh-remotes.md): probe the host's OS, CPU and libc over SSH, pick the local bundle
 * for that target, name it by content id, and copy it to `~/.cmux-engine/bundles/<id>` unless the
 * host already has that id. The copy is one gzip archive appended from the byte the host already
 * has, so an interrupted copy resumes; the host checks its sha256, unpacks it, proves its Node
 * runs, and only then marks it complete. The launcher (tunnel.ts) then runs
 * `<bundle>/node <bundle>/server/bin.mjs serve ...` from that directory.
 *
 * SSH runs with the user's own config, keys and agent; nothing here reads or copies a key.
 */
import * as NodeChildProcess from "node:child_process";
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodeFSP from "node:fs/promises";
import * as NodePath from "node:path";

import type { DesktopSshEnvironmentTarget } from "@cmux-engine/contracts";
import * as Effect from "effect/Effect";
import * as FileSystem from "effect/FileSystem";
import type * as Path from "effect/Path";
import type { ChildProcessSpawner } from "effect/process";

import type { SshAuthOptions } from "./auth.ts";
import { runSshCommand, shellSingleQuote, sshTargetLogFields } from "./command.ts";
import { type SshCommandError, type SshInvalidTargetError, SshLaunchError } from "./errors.ts";
import type { PrepareRemoteRunner, RemoteEngineRunnerOptions } from "./tunnel.ts";

export const REMOTE_BUNDLE_TARGETS = [
  "darwin-arm64",
  "darwin-x64",
  "linux-x64",
  "linux-arm64",
] as const;
export type RemoteBundleTarget = (typeof REMOTE_BUNDLE_TARGETS)[number];

/** Env var naming the directory of per-target bundles: `<dir>/<os-arch>/` or `<dir>/<os-arch>.tar.gz`. */
export const REMOTE_BUNDLES_DIR_ENV = "CMUX_ENGINE_REMOTE_BUNDLES_DIR";

const PROBE_TIMEOUT_MS = 30_000;
const STATE_TIMEOUT_MS = 30_000;
// A 200 MB archive over a slow link; ServerAliveInterval still drops a dead connection in 45 s.
const UPLOAD_TIMEOUT_MS = 60 * 60_000;
// sha256 + unpack of a ~500 MB tree on a slow disk.
const INSTALL_TIMEOUT_MS = 10 * 60_000;

export interface RemotePlatform {
  readonly os: string;
  readonly arch: string;
  readonly libc: "musl" | "other";
  readonly target: RemoteBundleTarget | null;
}

export type LocalBundleSource =
  | { readonly kind: "dir"; readonly path: string }
  | { readonly kind: "archive"; readonly path: string };

export interface RemoteBundleOptions {
  /** `CMUX_ENGINE_REMOTE_BUNDLES_DIR`, or the app's `Resources/engine-remotes`. */
  readonly bundlesDir: string | null;
  /** The engine bundle this server runs from, used for hosts of the same target. */
  readonly ownBundle: { readonly target: RemoteBundleTarget; readonly dir: string } | null;
  /** Where archives built from bundle directories are cached on this machine. */
  readonly cacheDir: string;
}

const launchError = (message: string, cause?: unknown) =>
  new SshLaunchError({ message, stdout: "", ...(cause === undefined ? {} : { cause }) });

export function remoteBundleTargetOf(os: string, arch: string): RemoteBundleTarget | null {
  const o = os.trim();
  const a = arch.trim();
  if (o === "Darwin" && a === "arm64") return "darwin-arm64";
  if (o === "Darwin" && a === "x86_64") return "darwin-x64";
  if (o === "Linux" && (a === "x86_64" || a === "amd64")) return "linux-x64";
  if (o === "Linux" && (a === "aarch64" || a === "arm64")) return "linux-arm64";
  return null;
}

const PROBE_SCRIPT = `printf 'os=%s\\n' "$(uname -s)"
printf 'arch=%s\\n' "$(uname -m)"
if ls /lib/ld-musl-* >/dev/null 2>&1; then echo libc=musl; else echo libc=other; fi`;

const shArgs = (script: string) => ["sh", "-c", shellSingleQuote(script)];

export const probeRemotePlatform = Effect.fn("ssh/bundle.probeRemotePlatform")(function* (
  target: DesktopSshEnvironmentTarget,
  auth: SshAuthOptions,
): Effect.fn.Return<
  RemotePlatform,
  SshCommandError | SshInvalidTargetError,
  ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path
> {
  const { stdout } = yield* runSshCommand(target, {
    ...auth,
    remoteCommandArgs: shArgs(PROBE_SCRIPT),
    timeoutMs: PROBE_TIMEOUT_MS,
  });
  const values = new Map<string, string>();
  for (const line of stdout.split(/\r?\n/u)) {
    const match = /^(os|arch|libc)=(.*)$/u.exec(line.trim());
    if (match?.[1] !== undefined && match[2] !== undefined) values.set(match[1], match[2]);
  }
  const os = values.get("os") ?? "";
  const arch = values.get("arch") ?? "";
  const libc = values.get("libc") === "musl" ? "musl" : "other";
  return { os, arch, libc, target: libc === "musl" ? null : remoteBundleTargetOf(os, arch) };
});

const isFile = (path: string) => {
  try {
    return NodeFS.statSync(path).isFile();
  } catch {
    return false;
  }
};

/** The local bundle for `target`: an archive or directory in the bundles dir, else this engine's own. */
export function resolveLocalBundle(
  options: RemoteBundleOptions,
  target: RemoteBundleTarget,
): LocalBundleSource | null {
  if (options.bundlesDir !== null) {
    const archive = NodePath.join(options.bundlesDir, `${target}.tar.gz`);
    if (isFile(archive)) return { kind: "archive", path: archive };
    const dir = NodePath.join(options.bundlesDir, target);
    if (isFile(NodePath.join(dir, "node")) && isFile(NodePath.join(dir, "server", "bin.mjs"))) {
      return { kind: "dir", path: dir };
    }
  }
  if (options.ownBundle !== null && options.ownBundle.target === target) {
    return { kind: "dir", path: options.ownBundle.dir };
  }
  return null;
}

/** The bundle this process runs from (`<dir>/node <dir>/server/bin.mjs`), if it runs from one. */
export function detectOwnBundle(): RemoteBundleOptions["ownBundle"] {
  const dir = NodePath.dirname(process.execPath);
  if (
    !isFile(NodePath.join(dir, "server", "bin.mjs")) ||
    !isFile(NodePath.join(dir, "BUNDLE.json"))
  ) {
    return null;
  }
  const target = `${process.platform}-${process.arch}`;
  return REMOTE_BUNDLE_TARGETS.find((candidate) => candidate === target) === undefined
    ? null
    : { target: target as RemoteBundleTarget, dir };
}

// ---------- content id and local archive ----------

const sha256File = (path: string) =>
  new Promise<string>((resolve, reject) => {
    const hash = NodeCrypto.createHash("sha256");
    NodeFS.createReadStream(path)
      .on("data", (chunk) => hash.update(chunk))
      .on("error", reject)
      .on("end", () => resolve(hash.digest("hex")));
  });

// Content id of a bundle directory: sha256 over every entry's path, type, exec bit and content
// (or link text), in sorted order. Stable across copies, unlike the tar bytes.
async function hashBundleDir(root: string): Promise<string> {
  const entries: string[] = [];
  const walk = async (relative: string) => {
    const names = (await NodeFSP.readdir(NodePath.join(root, relative))).toSorted();
    for (const name of names) {
      const rel = relative === "" ? name : `${relative}/${name}`;
      const abs = NodePath.join(root, rel);
      const stat = await NodeFSP.lstat(abs);
      if (stat.isSymbolicLink()) {
        entries.push(`l ${rel} ${await NodeFSP.readlink(abs)}`);
      } else if (stat.isDirectory()) {
        entries.push(`d ${rel}`);
        await walk(rel);
      } else if (stat.isFile()) {
        const exec = (stat.mode & 0o111) !== 0 ? "x" : "-";
        entries.push(`f ${rel} ${exec} ${await sha256File(abs)}`);
      }
    }
  };
  await walk("");
  return NodeCrypto.createHash("sha256").update(entries.join("\n")).digest("hex");
}

interface PreparedArchive {
  readonly id: string;
  readonly archivePath: string;
  readonly archiveSha256: string;
  readonly archiveSize: number;
}

const preparedArchives = new Map<string, Promise<PreparedArchive>>();

const runLocal = (command: string, args: ReadonlyArray<string>, env: NodeJS.ProcessEnv) =>
  new Promise<void>((resolve, reject) => {
    const child = NodeChildProcess.spawn(command, [...args], {
      env: { ...process.env, ...env },
      stdio: ["ignore", "ignore", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", (chunk: Buffer) => {
      stderr = (stderr + chunk.toString("utf8")).slice(-4000);
    });
    child.on("error", reject);
    child.on("exit", (code) =>
      code === 0 ? resolve() : reject(new Error(`${command} exited ${code}: ${stderr.trim()}`)),
    );
  });

async function prepareArchive(
  source: LocalBundleSource,
  cacheDir: string,
): Promise<PreparedArchive> {
  if (source.kind === "archive") {
    const archiveSha256 = await sha256File(source.path);
    const { size } = await NodeFSP.stat(source.path);
    return {
      id: archiveSha256.slice(0, 32),
      archivePath: source.path,
      archiveSha256,
      archiveSize: size,
    };
  }
  const id = (await hashBundleDir(source.path)).slice(0, 32);
  await NodeFSP.mkdir(cacheDir, { recursive: true, mode: 0o700 });
  const archivePath = NodePath.join(cacheDir, `${id}.tar.gz`);
  const shaPath = `${archivePath}.sha256`;
  try {
    const archiveSha256 = (await NodeFSP.readFile(shaPath, "utf8")).trim();
    const { size } = await NodeFSP.stat(archivePath);
    if (/^[0-9a-f]{64}$/u.test(archiveSha256)) {
      return { id, archivePath, archiveSha256, archiveSize: size };
    }
  } catch {
    // Not cached yet.
  }
  const temporary = `${archivePath}.${process.pid}.tmp`;
  // macOS tar would add AppleDouble `._*` files and extended headers other tars warn about.
  const macArgs = process.platform === "darwin" ? ["--no-mac-metadata", "--no-xattrs"] : [];
  await runLocal("tar", [...macArgs, "-czf", temporary, "-C", source.path, "."], {
    COPYFILE_DISABLE: "1",
  });
  const archiveSha256 = await sha256File(temporary);
  await NodeFSP.rename(temporary, archivePath);
  await NodeFSP.writeFile(shaPath, `${archiveSha256}\n`, { mode: 0o600 });
  // Older archives of other bundle versions are not needed once a new one exists.
  for (const name of await NodeFSP.readdir(cacheDir)) {
    if (name !== `${id}.tar.gz` && name !== `${id}.tar.gz.sha256` && name.endsWith(".tar.gz")) {
      await NodeFSP.rm(NodePath.join(cacheDir, name), { force: true });
      await NodeFSP.rm(NodePath.join(cacheDir, `${name}.sha256`), { force: true });
    }
  }
  const { size } = await NodeFSP.stat(archivePath);
  return { id, archivePath, archiveSha256, archiveSize: size };
}

const prepareArchiveOnce = (source: LocalBundleSource, cacheDir: string) => {
  const stamp = (() => {
    try {
      const marker =
        source.kind === "dir" ? NodePath.join(source.path, "BUNDLE.json") : source.path;
      const stat = NodeFS.statSync(marker);
      return `${stat.mtimeMs}:${stat.size}`;
    } catch {
      return "none";
    }
  })();
  const key = `${source.kind}:${source.path}:${stamp}`;
  let pending = preparedArchives.get(key);
  if (pending === undefined) {
    pending = prepareArchive(source, cacheDir);
    preparedArchives.set(key, pending);
    pending.catch(() => preparedArchives.delete(key));
  }
  return pending;
};

// ---------- remote install ----------

const REMOTE_STATE_SCRIPT = `set -eu
ID="$1"
B="$HOME/.cmux-engine/bundles"
mkdir -p "$B"
chmod 700 "$HOME/.cmux-engine" 2>/dev/null || true
if [ "$(cat "$B/$ID/.install-complete" 2>/dev/null || true)" = "$ID" ]; then
  echo present
  exit 0
fi
P="$B/.incoming-$ID.tar.gz"
if [ -f "$P" ]; then echo "partial $(wc -c < "$P" | tr -d ' ')"; else echo "partial 0"; fi`;

const REMOTE_RESET_SCRIPT = `set -eu
rm -f "$HOME/.cmux-engine/bundles/.incoming-$1.tar.gz"`;

const REMOTE_INSTALL_SCRIPT = `set -eu
ID="$1"
SHA="$2"
B="$HOME/.cmux-engine/bundles"
P="$B/.incoming-$ID.tar.gz"
S="$B/.staging-$ID.$$"
for TOOL in tar gzip; do
  command -v "$TOOL" >/dev/null 2>&1 || { printf 'This host needs %s to unpack the cmux engine. Install it and try again.\\n' "$TOOL" >&2; exit 5; }
done
if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum < "$P" | cut -d' ' -f1)"
else
  ACTUAL="$(shasum -a 256 < "$P" | cut -d' ' -f1)"
fi
if [ "$ACTUAL" != "$SHA" ]; then
  rm -f "$P"
  printf 'The copied cmux engine was damaged in transfer (checksum mismatch). Try again.\\n' >&2
  exit 3
fi
trap 'rm -rf "$S"' EXIT
rm -rf "$S"
mkdir -p "$S"
tar -xzf "$P" -C "$S"
if ! "$S/node" --version >/dev/null 2>&1; then
  printf 'The cmux engine for %s does not run on this host (%s).\\n' "$(uname -s) $(uname -m)" "$("$S/node" --version 2>&1 | head -n 1)" >&2
  exit 4
fi
printf '%s\\n' "$ID" > "$S/.install-complete"
if [ "$(cat "$B/$ID/.install-complete" 2>/dev/null || true)" != "$ID" ]; then
  rm -rf "$B/$ID"
  mv "$S" "$B/$ID"
fi
rm -f "$P"
echo installed`;

const scriptArgs = (script: string, args: ReadonlyArray<string>) => [
  "sh",
  "-c",
  shellSingleQuote(script),
  "cmux-engine-bundle",
  ...args.map(shellSingleQuote),
];

export interface EnsuredRemoteBundle {
  readonly id: string;
  readonly target: RemoteBundleTarget;
  readonly copiedBytes: number;
}

export const ensureRemoteBundle = Effect.fn("ssh/bundle.ensureRemoteBundle")(function* (
  target: DesktopSshEnvironmentTarget,
  auth: SshAuthOptions,
  options: RemoteBundleOptions,
): Effect.fn.Return<
  EnsuredRemoteBundle,
  SshCommandError | SshInvalidTargetError | SshLaunchError,
  ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path
> {
  const platform = yield* probeRemotePlatform(target, auth);
  const host = `${platform.os} ${platform.arch}`.trim() || "unknown";
  if (platform.target === null) {
    return yield* launchError(
      platform.libc === "musl"
        ? `${target.alias || target.hostname} runs ${host} with musl libc. cmux runs agents on macOS (Apple silicon or Intel) and on Linux with glibc (x86_64 or arm64).`
        : `${target.alias || target.hostname} runs ${host}. cmux runs agents on macOS (Apple silicon or Intel) and on Linux (x86_64 or arm64).`,
    );
  }
  const bundleTarget = platform.target;
  const source = resolveLocalBundle(options, bundleTarget);
  if (source === null) {
    return yield* launchError(
      `This cmux build has no engine for ${bundleTarget} hosts, so it cannot run agents on ${target.alias || target.hostname}.` +
        (options.bundlesDir === null
          ? ` Set ${REMOTE_BUNDLES_DIR_ENV} to a folder with a ${bundleTarget}/ bundle.`
          : ` Looked in ${options.bundlesDir}.`),
    );
  }
  yield* Effect.logInfo("ssh.bundle.resolved", {
    ...sshTargetLogFields(target),
    host,
    bundleTarget,
    source: source.path,
  });
  const archive = yield* Effect.tryPromise({
    try: () => prepareArchiveOnce(source, options.cacheDir),
    catch: (cause) =>
      launchError(`Could not package the cmux engine for ${bundleTarget}: ${String(cause)}`, cause),
  });
  const runScript = (script: string, args: ReadonlyArray<string>, timeoutMs: number) =>
    runSshCommand(target, { ...auth, remoteCommandArgs: scriptArgs(script, args), timeoutMs });

  const state = (yield* runScript(
    REMOTE_STATE_SCRIPT,
    [archive.id],
    STATE_TIMEOUT_MS,
  )).stdout.trim();
  if (state.endsWith("present")) {
    yield* Effect.logInfo("ssh.bundle.present", { ...sshTargetLogFields(target), id: archive.id });
    return { id: archive.id, target: bundleTarget, copiedBytes: 0 };
  }
  let offset = Number.parseInt(/partial (\d+)/u.exec(state)?.[1] ?? "0", 10);
  if (!Number.isInteger(offset) || offset < 0 || offset > archive.archiveSize) {
    yield* runScript(REMOTE_RESET_SCRIPT, [archive.id], STATE_TIMEOUT_MS);
    offset = 0;
  }
  yield* Effect.logInfo("ssh.bundle.copy.start", {
    ...sshTargetLogFields(target),
    id: archive.id,
    bytes: archive.archiveSize,
    resumeAt: offset,
  });
  if (offset < archive.archiveSize) {
    const fileSystem = yield* FileSystem.FileSystem;
    yield* runSshCommand(target, {
      ...auth,
      remoteCommandArgs: shArgs(
        `cat >> "$HOME/.cmux-engine/bundles/.incoming-${archive.id}.tar.gz"`,
      ),
      stdinStream: fileSystem.stream(archive.archivePath, { offset }),
      timeoutMs: UPLOAD_TIMEOUT_MS,
    }).pipe(
      Effect.mapError((error) =>
        error._tag === "SshCommandError"
          ? launchError(
              `Copying the cmux engine to ${target.alias || target.hostname} stopped: ${error.message} Adding the machine again resumes the copy.`,
              error,
            )
          : error,
      ),
    );
  }
  yield* runScript(
    REMOTE_INSTALL_SCRIPT,
    [archive.id, archive.archiveSha256],
    INSTALL_TIMEOUT_MS,
  ).pipe(
    Effect.mapError((error) =>
      error._tag === "SshCommandError" && error.exitCode !== 255
        ? launchError(error.stderr.trim() || error.message, error)
        : error,
    ),
  );
  yield* Effect.logInfo("ssh.bundle.installed", {
    ...sshTargetLogFields(target),
    id: archive.id,
    copiedBytes: archive.archiveSize - offset,
  });
  return { id: archive.id, target: bundleTarget, copiedBytes: archive.archiveSize - offset };
});

/** A `prepareRemoteRunner` for the SSH manager: copy the bundle, then launch from it. */
export const makeBundleRunnerPreparer =
  (options: RemoteBundleOptions): PrepareRemoteRunner =>
  ({ target, authOptions, runner }) =>
    // A dev runner (a source checkout on the remote) needs no bundle.
    runner?.nodeScriptPath?.trim()
      ? Effect.succeed(runner)
      : ensureRemoteBundle(target, authOptions, options).pipe(
          Effect.map((bundle): RemoteEngineRunnerOptions => ({ ...runner, bundleId: bundle.id })),
        );
