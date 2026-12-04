import { spawn } from "node:child_process";
import { lstatSync, mkdtempSync, realpathSync, rmSync, statSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import type { FolderGit, FolderManifest } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_MAX_BYTES, FOLDER_MAX_FILES } from "@cloud-ts/protocol/ext/folder";
import type { BlobRef } from "@cloud-ts/protocol/ext/move";
import { MOVE_CHUNK_BYTES } from "@cloud-ts/protocol/ext/move";
import type { CloudClient } from "./index.ts";
import { blobs } from "./move.ts";
import { type BlobIO, MOVE_MAX_UNTRACKED_BYTES, MoveError, git, looksSecret, sha256, snapshot } from "./move-git.ts";

// A folder of this computer as a new Cloud thread's working folder (protocol/src/ext/folder.ts).
// `prepareFolder` decides what goes (fast, before the thread is asked for: a folder over the
// cap is refused here); `sendFolder` packs it and streams the pack up in chunks while the
// control plane places the machine, then posts the manifest. Needs `git` and `tar` on PATH.

export { FOLDER_MAX_BYTES, FOLDER_MAX_FILES } from "@cloud-ts/protocol/ext/folder";

export class FolderError extends Error {
  constructor(
    readonly code: "too_big" | "not_a_folder" | "pack_failed",
    message: string,
  ) {
    super(message);
  }
}

/** Folders never worth sending (dependencies, build output, caches), by name at any depth. */
const JUNK_DIRS = new Set([
  "node_modules", ".git", ".hg", ".svn", "dist", "build", "out", "target", ".next", ".nuxt", ".svelte-kit", ".turbo", ".cache",
  ".parcel-cache", ".gradle", "coverage", "__pycache__", ".venv", "venv", ".tox", ".mypy_cache", ".pytest_cache", ".ruff_cache",
  "DerivedData", "Pods", ".build", ".Trash", ".idea", ".vscode-test", "bower_components", ".terraform",
]); // prettier-ignore
const JUNK_FILES = /(^|\/)(\.DS_Store|Thumbs\.db)$|\.(pyc|pyo|class|o|obj|swp)$/;

export type PreparedFolder = {
  cwd: string;
  name: string;
  kind: "git" | "files";
  git?: FolderGit;
  /** git: the repository's top (or the folder, re-rooted); files: the folder. */
  root: string;
  /** git: pack these commits (`full`: with their history); files: tar these paths. */
  commits?: string[];
  full?: boolean;
  paths?: string[];
  skipped: string[];
  files: number;
  bytes: number;
};

/**
 * Whether a chat's folder is one to bring to the machine: a project folder, not the root, the
 * home folder (or one above it) or the temp folder, which is what a chat with no folder picked
 * gets.
 */
export function isProjectFolder(cwd: string | undefined): cwd is string {
  if (!cwd || !cwd.startsWith("/")) return false;
  let real: string;
  try {
    real = realpathSync(cwd);
    if (!statSync(real).isDirectory()) return false;
  } catch {
    return false;
  }
  const home = realOr(homedir());
  if (real === "/" || home === real || home.startsWith(`${real}/`)) return false;
  const temps = new Set(["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp", tmpdir(), realOr(tmpdir())].map((p) => p.replace(/\/+$/, "")));
  return !temps.has(real);
}

function realOr(p: string) {
  try {
    return realpathSync(p);
  } catch {
    return p;
  }
}

const mb = (n: number) => `${(n / 1e6).toFixed(n < 10e6 ? 1 : 0)} MB`;

function tooBig(name: string, files: number, bytes: number, isGit: boolean): FolderError {
  const what = isGit ? "Add the large paths to .gitignore" : "Make it a git repository with a .gitignore, or add one";
  return new FolderError(
    "too_big",
    `${name} holds ${mb(bytes)} in ${files.toLocaleString("en-US")} files; a Cloud chat brings at most ${mb(FOLDER_MAX_BYTES)} ` +
      `and ${FOLDER_MAX_FILES.toLocaleString("en-US")} files of its folder. ${what}, or pick a smaller folder.`,
  );
}

/** Sizes on disk of `paths` below `dir`, refusing the folder once a cap is passed. */
function measure(dir: string, paths: string[], name: string, isGit: boolean): number {
  if (paths.length > FOLDER_MAX_FILES) throw tooBig(name, paths.length, NaN, isGit);
  let bytes = 0;
  for (const p of paths) {
    bytes += lstatSync(join(dir, p), { throwIfNoEntry: false })?.size ?? 0;
    if (bytes > FOLDER_MAX_BYTES) throw tooBig(name, paths.length, bytes, isGit);
  }
  return bytes;
}

const lines = (s: string, sepChar = "\n") => s.split(sepChar).filter(Boolean);

/** Decide what of `cwd` goes to the machine. Throws FolderError "too_big" (nothing sent) over the caps. */
export async function prepareFolder(cwd: string): Promise<PreparedFolder> {
  if (!statSync(cwd, { throwIfNoEntry: false })?.isDirectory()) throw new FolderError("not_a_folder", `${cwd} is not a folder`);
  const name = basename(resolve(cwd));
  const top = await git(cwd, ["rev-parse", "--show-toplevel"], { ok: true });
  const hasHead = top.code === 0 && (await git(cwd, ["rev-parse", "--verify", "-q", "HEAD^{commit}"], { ok: true })).code === 0;
  if (!hasHead) return prepareFiles(cwd, name, top.code === 0);

  const subdir = (await git(cwd, ["rev-parse", "--show-prefix"])).stdout.trim().replace(/\/$/, "");
  const s = await snapshot(cwd, subdir ? { only: subdir } : {});
  const root = s.root;
  let g: FolderGit;
  let full = false;
  if (!subdir) {
    // The branch's history when the repository is small; else its last commit (a shallow copy:
    // `git fetch --deepen` on the machine brings more from the remote).
    const shallowHere = (await git(root, ["rev-parse", "--is-shallow-repository"])).stdout.trim() === "true";
    full = !shallowHere && (await packedBytes(root)) <= 64 * 1024 * 1024;
    const remote = (await git(root, ["config", "--get", "remote.origin.url"], { ok: true })).stdout.trim().replace(/(\w+:\/\/)[^/@\s]+@/, "$1");
    g = { branch: s.branch, head: s.head, index: s.index, worktree: s.worktree, tree: s.tree, shallow: full ? [] : [s.head], subdir: "", ...(remote ? { remote } : {}) };
  } else {
    // Only this folder: its trees in the three states, on commits of their own whose root is
    // the folder. Changes elsewhere in the repository stay here.
    const treeAt = async (c: string) => {
      const r = await git(root, ["rev-parse", "--verify", "-q", `${c}:${subdir}`], { ok: true });
      return r.code === 0 ? r.stdout.trim() : (await git(root, ["mktree"], { input: "" })).stdout.trim();
    };
    const [ht, it, wt] = [await treeAt(s.head), await treeAt(s.index), await treeAt(s.worktree)];
    const subject = (await git(root, ["log", "-1", "--format=%s", s.head])).stdout.trim();
    const head = (await git(root, ["commit-tree", ht, "-m", `${subject}\n\ncmux: ${subdir}/ of ${s.head}`])).stdout.trim();
    const index = (await git(root, ["commit-tree", it, "-p", head, "-m", "cmux move: index"])).stdout.trim();
    const worktree = (await git(root, ["commit-tree", wt, "-p", head, "-m", "cmux move: worktree"])).stdout.trim();
    g = { branch: s.branch, head, index, worktree, tree: wt, shallow: [], subdir };
  }
  const paths = lines((await git(root, ["ls-tree", "-r", "-z", "--name-only", g.worktree])).stdout, "\0");
  const bytes = measure(cwd, paths, name, true);
  const skipped = s.skipped.map((p) => (subdir && p.startsWith(`${subdir}/`) ? p.slice(subdir.length + 1) : p));
  return { cwd, name, kind: "git", git: g, root, commits: [g.head, g.index, g.worktree], full, skipped, files: paths.length, bytes };
}

async function packedBytes(root: string): Promise<number> {
  const out = (await git(root, ["count-objects", "-v"], { ok: true })).stdout;
  const kib = (k: string) => Number(new RegExp(`^${k}: (\\d+)`, "m").exec(out)?.[1] ?? 0);
  return (kib("size") + kib("size-pack")) * 1024;
}

/** A folder that is not (or not yet) a git repository: its files minus junk, secrets and what a .gitignore excludes. */
async function prepareFiles(cwd: string, name: string, inRepo: boolean): Promise<PreparedFolder> {
  const skipped: string[] = [];
  const paths: string[] = [];
  const add = async (dir: string, prefix: string, depth: number) => {
    let listed: string[];
    if (inRepo || depth > 0) listed = lines((await git(dir, ["ls-files", "-z", "--cached", "--others", "--exclude-standard"])).stdout, "\0");
    else {
      // No repository: an empty one beside, so .gitignore files and the global excludes still apply.
      const gd = mkdtempSync(join(tmpdir(), "cmux-folder-"));
      try {
        await git(gd, ["init", "-q", "--bare"]);
        listed = lines((await git(dir, [`--git-dir=${gd}`, `--work-tree=${dir}`, "ls-files", "-z", "--others", "--exclude-standard"])).stdout, "\0");
      } finally {
        rmSync(gd, { recursive: true, force: true });
      }
    }
    for (const f of listed) {
      const rel = prefix + f;
      if (f.endsWith("/")) {
        // A repository inside the folder: its own files, by its own .gitignore (not its history).
        if (depth < 3 && !rel.split("/").some((p) => JUNK_DIRS.has(p))) await add(join(dir, f), rel, depth + 1);
        else skipped.push(rel);
        continue;
      }
      const parts = rel.split("/");
      if (parts.slice(0, -1).some((p) => JUNK_DIRS.has(p)) || JUNK_FILES.test(rel)) continue;
      const st = lstatSync(join(cwd, rel), { throwIfNoEntry: false });
      if (!st || !(st.isFile() || st.isSymbolicLink())) continue;
      if (looksSecret(rel) || st.size > MOVE_MAX_UNTRACKED_BYTES) skipped.push(rel);
      else paths.push(rel);
    }
  };
  await add(cwd, "", 0);
  const bytes = measure(cwd, paths, name, false);
  return { cwd, name, kind: "files", root: cwd, paths, skipped, files: paths.length, bytes };
}

// ---------- packing and streaming ----------

/** The packed folder as a byte stream: a git pack, or a tar.gz of its files. */
function produce(p: PreparedFolder): { out: AsyncIterable<Uint8Array>; done: Promise<void>; kill(): void } {
  let cmd: string[];
  let input: string;
  let env: Record<string, string> = {};
  if (p.kind === "git") {
    // --revs walks history (the whole branch); otherwise only the three commits' own trees.
    cmd = p.full ? ["git", "pack-objects", "--stdout", "-q", "--revs"] : ["git", "pack-objects", "--stdout", "-q"];
    input = p.full ? `${p.commits!.join("\n")}\n` : "";
  } else {
    const mac = process.platform === "darwin" ? ["--no-mac-metadata", "--no-acls", "--no-fflags"] : [];
    cmd = ["tar", "-czf", "-", "--no-xattrs", ...mac, "--null", "-T", "-"];
    input = p.paths!.map((x) => `${x}\0`).join("");
    env = { COPYFILE_DISABLE: "1" };
  }
  // Without history: every object of the three commits' trees, as "<sha> <path>" lines (the paths steer delta search).
  const objects = p.kind === "git" && !p.full ? git(p.root, ["rev-list", "--objects", "--no-walk", ...p.commits!]).then((r) => r.stdout) : null;
  const proc = spawn(cmd[0]!, cmd.slice(1), { cwd: p.root, env: { ...process.env, ...env }, stdio: ["pipe", "pipe", "pipe"] });
  let stderr = "";
  proc.stderr.on("data", (d) => (stderr += d));
  const exited = new Promise<number>((res, rej) => {
    proc.on("error", rej);
    proc.on("close", (code) => res(code ?? 1));
  });
  void (async () => {
    try {
      proc.stdin.end(objects ? await objects : input);
    } catch (e) {
      stderr += (e as Error).message;
      proc.kill();
    }
  })();
  const done = exited.then((code) => {
    if (code !== 0) throw new FolderError("pack_failed", `${cmd[0]} ${cmd[1]} failed: ${stderr.trim().split("\n").slice(-3).join(" ") || `exit ${code}`}`);
  });
  done.catch(() => {});
  return { out: proc.stdout as AsyncIterable<Uint8Array>, done, kill: () => proc.kill() };
}

/**
 * Cut a byte stream into the chunk store's chunks and upload them as they fill, `parallel` at
 * a time, while the stream is still being written. Refuses past `max` bytes.
 */
export async function streamUpload(io: BlobIO, src: AsyncIterable<Uint8Array>, o: { max: number; parallel?: number; name?: string }): Promise<BlobRef> {
  const shas: string[] = [];
  const inflight = new Set<Promise<void>>();
  let failed: unknown = null;
  let size = 0;
  let buf = new Uint8Array(MOVE_CHUNK_BYTES);
  let n = 0;
  const flush = async () => {
    if (!n) return;
    const chunk = buf.subarray(0, n);
    buf = new Uint8Array(MOVE_CHUNK_BYTES);
    n = 0;
    const sha = sha256(chunk);
    shas.push(sha);
    const put = io.put(sha, chunk).catch((e) => void (failed ??= e));
    const tracked = put.finally(() => inflight.delete(tracked));
    inflight.add(tracked);
    while (inflight.size >= (o.parallel ?? 6)) await Promise.race(inflight);
    if (failed) throw failed;
  };
  for await (const d of src) {
    size += d.byteLength;
    if (size > o.max) throw new FolderError("too_big", `${o.name ?? "the folder"} packs to more than ${mb(o.max)}; a Cloud chat brings at most that much`);
    for (let off = 0; off < d.byteLength; ) {
      const take = Math.min(MOVE_CHUNK_BYTES - n, d.byteLength - off);
      buf.set(d.subarray(off, off + take), n);
      n += take;
      off += take;
      if (n === MOVE_CHUNK_BYTES) await flush();
    }
  }
  await flush();
  await Promise.all(inflight);
  if (failed) throw failed;
  return { size, chunks: shas };
}

/** Pack the folder and stream it up; the manifest the machine unpacks it from. */
export async function uploadFolder(io: BlobIO, p: PreparedFolder): Promise<FolderManifest> {
  const src = produce(p);
  let payload: BlobRef;
  try {
    payload = await streamUpload(io, src.out, { max: FOLDER_MAX_BYTES, name: p.name });
    await src.done;
  } catch (e) {
    src.kill();
    throw e;
  }
  return { v: 1, name: p.name, kind: p.kind, payload, ...(p.git ? { git: p.git } : {}), skipped: p.skipped, files: p.files, bytes: p.bytes };
}

export type SentFolder = { manifest: FolderManifest; packMs: number };

/**
 * Upload a prepared folder for the thread that names `id` on `CreateThreadRequest.folder`,
 * then hand the control plane its manifest. A failure is handed over too, so the thread's
 * start ends with the reason instead of waiting.
 */
export async function sendFolder(client: CloudClient, id: string, p: PreparedFolder): Promise<SentFolder> {
  const t0 = performance.now();
  try {
    const manifest = await uploadFolder(blobs(client), p);
    const packMs = Math.round(performance.now() - t0);
    await client.call("POST", `/v1/folders/${encodeURIComponent(id)}`, { manifest });
    return { manifest, packMs };
  } catch (e) {
    const code = e instanceof FolderError || e instanceof MoveError ? e.code : "failed";
    await client.call("POST", `/v1/folders/${encodeURIComponent(id)}`, { error: (e as Error).message, code }).catch(() => {});
    throw e;
  }
}
