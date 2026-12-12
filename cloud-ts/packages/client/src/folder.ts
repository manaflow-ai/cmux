import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { lstatSync, mkdtempSync, readFileSync, readlinkSync, realpathSync, rmSync, statSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import type { FolderGit, FolderManifest } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_MAX_BYTES, FOLDER_MAX_FILES, folderHome } from "@cloud-ts/protocol/ext/folder";
import { portableGitRemote } from "@cloud-ts/protocol/ext/github";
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

/** A repository whose objects take more than this comes as its last commit only. */
export const HISTORY_MAX_BYTES = 64 * 1024 * 1024;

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
  /** Removes what preparing made (a scratch repository); `uploadFolder` calls it. */
  discard?: () => void;
};

const AGENT_HOME = /\/Library\/Application Support\/(?:cmux|cmux-next|cmux-next\/builds\/[^/]+)\/agent-home(?:\/|$)/;

/**
 * Whether a chat's folder is one to bring to the machine: a project folder, not the root, the
 * home folder (or one above it), the temp folder or cmux's agent-home folder, which is what a chat
 * with no folder picked gets.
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
  // cmux's private folder for a chat in no project (webviews sessionList.ts `isAgentHome`).
  if (AGENT_HOME.test(real)) return false;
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
    `${name} holds over ${Number.isFinite(bytes) ? `${mb(bytes)} in ` : ""}${files.toLocaleString("en-US")} files; a Cloud chat brings at most ${mb(FOLDER_MAX_BYTES)} ` +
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
export async function prepareFolder(cwd: string, o: { historyMaxBytes?: number } = {}): Promise<PreparedFolder> {
  if (!statSync(cwd, { throwIfNoEntry: false })?.isDirectory()) throw new FolderError("not_a_folder", `${cwd} is not a folder`);
  const name = basename(resolve(cwd));
  const top = await git(cwd, ["rev-parse", "--show-toplevel"], { ok: true });
  const hasHead = top.code === 0 && (await git(cwd, ["rev-parse", "--verify", "-q", "HEAD^{commit}"], { ok: true })).code === 0;
  if (!hasHead) return prepareFiles(cwd, name, top.code === 0);

  const subdir = (await git(cwd, ["rev-parse", "--show-prefix"])).stdout.trim().replace(/\/$/, "");
  let g: FolderGit;
  let root: string;
  let skipped: string[];
  let full = false;
  let scratch: string | null = null;
  if (!subdir) {
    const s = await snapshot(cwd);
    root = s.root;
    skipped = s.skipped;
    // The branch's history when the repository is small; else its last commit (a shallow copy:
    // `git fetch --deepen` on the machine brings more from the remote).
    const shallowHere = (await git(root, ["rev-parse", "--is-shallow-repository"])).stdout.trim() === "true";
    full = !shallowHere && (await packedBytes(root)) <= (o.historyMaxBytes ?? HISTORY_MAX_BYTES);
    // A proxy of this computer in front of GitHub (a git cache or gate on loopback) is no use on the machine: GitHub's own URL goes.
    const remote = portableGitRemote((await git(root, ["config", "--get", "remote.origin.url"], { ok: true })).stdout.trim().replace(/(\w+:\/\/)[^/@\s]+@/, "$1"));
    g = { branch: s.branch, head: s.head, index: s.index, worktree: s.worktree, tree: s.tree, shallow: full ? [] : [s.head], subdir: "", ...(remote ? { remote } : {}) };
  } else {
    root = mkdtempSync(join(tmpdir(), "cmux-folder-"));
    try {
      ({ g, skipped } = await subtree(cwd, subdir, root));
    } catch (e) {
      rmSync(root, { recursive: true, force: true });
      throw e;
    }
    scratch = root;
  }
  const discard = () => scratch && rmSync(scratch, { recursive: true, force: true });
  try {
    const paths = lines((await git(root, ["ls-tree", "-r", "-z", "--full-tree", "--name-only", g.worktree])).stdout, "\0");
    const bytes = measure(cwd, paths, name, true);
    return { cwd, name, kind: "git", git: g, root, commits: [g.head, g.index, g.worktree], full, skipped, files: paths.length, bytes, discard };
  } catch (e) {
    discard();
    throw e;
  }
}

/** Git's blob id of some bytes (sha1 repositories). */
const blobId = (d: Uint8Array) => createHash("sha1").update(`blob ${d.byteLength}\0`).update(d).digest("hex");

/** A file on disk as git stores it: its mode and bytes (a link's target), or null when absent or not a file. */
function onDisk(path: string): { mode: string; data: Uint8Array } | null {
  const st = lstatSync(path, { throwIfNoEntry: false });
  if (!st) return null;
  if (st.isSymbolicLink()) return { mode: "120000", data: new TextEncoder().encode(readlinkSync(path)) };
  if (!st.isFile()) return null;
  return { mode: st.mode & 0o111 ? "100755" : "100644", data: readFileSync(path) };
}

/** `git cat-file --batch` for these objects: their bytes by id. */
async function catFiles(cwd: string, ids: string[]): Promise<Map<string, Uint8Array>> {
  const out = new Map<string, Uint8Array>();
  if (!ids.length) return out;
  const proc = spawn("git", ["cat-file", "--batch"], { cwd, stdio: ["pipe", "pipe", "pipe"] });
  proc.stdin.end(`${ids.join("\n")}\n`);
  const parts: Buffer[] = [];
  for await (const d of proc.stdout) parts.push(d as Buffer);
  const buf = Buffer.concat(parts);
  for (let off = 0; off < buf.length; ) {
    const nl = buf.indexOf(10, off);
    const [id, type, size] = buf.subarray(off, nl).toString().split(" ");
    if (type === "missing" || !size) throw new MoveError("missing_objects", `the repository lacks ${id}`);
    out.set(id!, buf.subarray(nl + 1, nl + 1 + Number(size)));
    off = nl + 1 + Number(size) + 1;
  }
  return out;
}

/**
 * A folder below a repository's top: that folder alone, as three commits whose root is the
 * folder (its last commit's files, the staged index, the files on disk), written by
 * `git fast-import` into a scratch repository. Changes elsewhere in the repository stay here.
 * The big repository is asked only for the folder's tree and the bytes of the files that
 * differ on disk: a subfolder of a huge repository (many packs) is as quick as a small one.
 */
async function subtree(cwd: string, subdir: string, scratch: string): Promise<{ g: FolderGit; skipped: string[] }> {
  const top = (await git(cwd, ["rev-parse", "--show-toplevel"])).stdout.trim();
  if ((await git(top, ["rev-parse", "--show-object-format"], { ok: true })).stdout.trim() === "sha256")
    throw new MoveError("git_failed", "a sha256 repository's subfolder cannot be brought yet; open the repository's top");
  const headId = (await git(top, ["rev-parse", "HEAD"])).stdout.trim();
  const br = await git(top, ["symbolic-ref", "-q", "--short", "HEAD"], { ok: true });
  const cut = (p: string) => p.slice(subdir.length + 1);
  type Entry = { mode: string; id: string };
  const headTree = new Map<string, Entry>();
  for (const e of lines((await git(top, ["ls-tree", "-r", "-z", "--full-tree", "HEAD", "--", `${subdir}/`])).stdout, "\0")) {
    const m = /^(\d+) \w+ ([0-9a-f]+)\t(.*)$/s.exec(e);
    if (m) headTree.set(cut(m[3]!), { mode: m[1]!, id: m[2]! });
  }
  const index = new Map<string, Entry>();
  for (const e of lines((await git(top, ["ls-files", "-s", "-z", "--", subdir])).stdout, "\0")) {
    const m = /^(\d+) ([0-9a-f]+) (\d)\t(.*)$/s.exec(e);
    if (!m) continue;
    if (m[3] !== "0") throw new MoveError("unmerged", "the index has unmerged files; finish the merge first");
    index.set(cut(m[4]!), { mode: m[1]!, id: m[2]! });
  }
  const skipped: string[] = [];
  const untracked: string[] = [];
  for (const f of lines((await git(top, ["ls-files", "--others", "--exclude-standard", "-z", "--", subdir])).stdout, "\0")) {
    const rel = cut(f);
    if (f.endsWith("/") || looksSecret(rel) || (statSync(join(cwd, rel), { throwIfNoEntry: false })?.size ?? 0) > MOVE_MAX_UNTRACKED_BYTES) skipped.push(rel);
    else untracked.push(rel);
  }
  // The files on disk: tracked ones as they are now (gone ones dropped), and the untracked ones.
  const disk = new Map<string, Entry & { data: Uint8Array }>();
  for (const [rel, e] of index) {
    if (e.mode === "160000") {
      disk.set(rel, { ...e, data: new Uint8Array() }); // a submodule: its commit, not its files
      continue;
    }
    const f = onDisk(join(cwd, rel));
    if (f) disk.set(rel, { mode: f.mode, id: blobId(f.data), data: f.data });
  }
  for (const rel of untracked) {
    const f = onDisk(join(cwd, rel));
    if (f) disk.set(rel, { mode: f.mode, id: blobId(f.data), data: f.data });
  }
  if (disk.size > FOLDER_MAX_FILES) throw tooBig(basename(resolve(cwd)), disk.size, NaN, true);
  // Bytes on disk serve every blob they match; only the others are read from the repository.
  const have = new Map<string, Uint8Array>();
  for (const e of disk.values()) if (e.mode !== "160000") have.set(e.id, e.data);
  const need = new Set<string>();
  for (const e of [...headTree.values(), ...index.values()]) if (e.mode !== "160000" && !have.has(e.id)) need.add(e.id);
  // The last commit rides in the same read, for its subject.
  const got = await catFiles(top, [headId, ...need]);
  const commitText = new TextDecoder().decode(got.get(headId));
  got.delete(headId);
  for (const [id, d] of got) have.set(id, d);
  const subject = commitText.slice(commitText.indexOf("\n\n") + 2).split("\n")[0] ?? "";

  await git(scratch, ["init", "-q", "--bare"]);
  const proc = spawn("git", ["fast-import", "--quiet", "--done"], { cwd: scratch, stdio: ["pipe", "ignore", "pipe"] });
  let stderr = "";
  proc.stderr.on("data", (d) => (stderr += d));
  const exited = new Promise<number>((res, rej) => {
    proc.on("error", rej);
    proc.on("close", (c) => res(c ?? 1));
  });
  const write = async (d: string | Uint8Array) => {
    if (!proc.stdin.write(d)) await new Promise((r) => proc.stdin.once("drain", r));
  };
  const marks = new Map<string, number>();
  for (const [id, d] of have) {
    marks.set(id, marks.size + 1);
    await write(`blob\nmark :${marks.size}\ndata ${d.byteLength}\n`);
    await write(d);
    await write("\n");
  }
  const who = "cmux move <move@cmux.invalid> 946684800 +0000";
  const commit = async (ref: string, mark: number, message: string, files: Map<string, Entry>, parent?: number) => {
    const msg = Buffer.from(message);
    await write(`commit ${ref}\nmark :${mark}\ncommitter ${who}\ndata ${msg.byteLength}\n`);
    await write(msg);
    await write(`\n${parent ? `from :${parent}\n` : ""}deleteall\n`);
    for (const [rel, e] of files) {
      if (/[\n"]/.test(rel)) throw new MoveError("git_failed", `cannot carry the file name ${JSON.stringify(rel)}`);
      await write(e.mode === "160000" ? `M 160000 ${e.id} ${rel}\n` : `M ${e.mode} :${marks.get(e.id)} ${rel}\n`);
    }
    await write("\n");
  };
  const base = 1_000_000_000;
  await commit("refs/heads/head", base, `${subject}\n\ncmux: ${subdir}/ of ${headId}`, headTree);
  await commit("refs/heads/index", base + 1, "cmux move: index", index, base);
  await commit("refs/heads/worktree", base + 2, "cmux move: worktree", disk, base);
  await write("done\n");
  proc.stdin.end();
  if ((await exited) !== 0) throw new MoveError("git_failed", `git fast-import failed: ${stderr.trim().split("\n").slice(-3).join(" ")}`);
  const ref = async (r: string) => (await git(scratch, ["rev-parse", r])).stdout.trim();
  const g: FolderGit = {
    branch: br.code === 0 ? br.stdout.trim() : null,
    head: await ref("refs/heads/head"),
    index: await ref("refs/heads/index"),
    worktree: await ref("refs/heads/worktree"),
    tree: await ref("refs/heads/worktree^{tree}"),
    shallow: [],
    subdir,
  };
  return { g, skipped };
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
  // The caps are checked as the files are found: a folder of many repositories (a workspace of worktrees) is
  // refused after the first few, not after every one of them was listed (minutes, seen on a 120 GB folder).
  let bytes = 0;
  const over = () => paths.length > FOLDER_MAX_FILES || bytes > FOLDER_MAX_BYTES;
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
        if (over()) throw tooBig(name, paths.length, bytes, false);
        continue;
      }
      const parts = rel.split("/");
      if (parts.slice(0, -1).some((p) => JUNK_DIRS.has(p)) || JUNK_FILES.test(rel)) continue;
      const st = lstatSync(join(cwd, rel), { throwIfNoEntry: false });
      if (!st || !(st.isFile() || st.isSymbolicLink())) continue;
      if (looksSecret(rel) || st.size > MOVE_MAX_UNTRACKED_BYTES) skipped.push(rel);
      else {
        paths.push(rel);
        bytes += st.size;
        if (over()) throw tooBig(name, paths.length, bytes, false);
      }
    }
  };
  await add(cwd, "", 0);
  measure(cwd, paths, name, false);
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

/** `p` with its links resolved, when it can be: a home or a folder reached through one (`/var` and `/private/var`) still compares. */
export function real(p: string): string {
  try {
    return realpathSync(p);
  } catch {
    return p;
  }
}

/** Pack the folder and stream it up; the manifest the machine unpacks it from. */
export async function uploadFolder(io: BlobIO, p: PreparedFolder): Promise<FolderManifest> {
  let payload: BlobRef;
  try {
    const src = produce(p);
    try {
      payload = await streamUpload(io, src.out, { max: FOLDER_MAX_BYTES, name: p.name });
      await src.done;
    } catch (e) {
      src.kill();
      throw e;
    }
  } finally {
    p.discard?.();
  }
  const home = folderHome(real(p.cwd), real(homedir()));
  return { v: 1, name: p.name, ...(home ? { home } : {}), kind: p.kind, payload, ...(p.git ? { git: p.git } : {}), skipped: p.skipped, files: p.files, bytes: p.bytes };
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
