import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { open } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, sep } from "node:path";
import type { AgentKind } from "@cloud-ts/protocol";
import type { BlobRef, MoveGit, MoveTranscriptFile } from "@cloud-ts/protocol/ext/move";
import { MOVE_CHUNK_BYTES, MOVE_MAX_BYTES } from "@cloud-ts/protocol/ext/move";

// The half of a move that touches a disk: working tree <-> three commits and a bundle, files <->
// content-addressed chunks, and where each harness keeps a session's transcript. Used by the
// person's computer (packages/client/src/move.ts) and by the machine (apps/machine/src/ext/move.ts),
// so both directions run the same code. Needs `git` on PATH and a Node-compatible runtime.

const REF = "refs/cmux/move";
/** Untracked files bigger than this stay behind (tracked files always travel). */
export const MOVE_MAX_UNTRACKED_BYTES = 50 * 1024 * 1024;

export class MoveError extends Error {
  constructor(
    readonly code: "not_a_repo" | "no_commits" | "unmerged" | "conflict" | "missing_objects" | "too_big" | "no_transcript" | "unsupported_harness" | "git_failed",
    message: string,
    readonly files: string[] = [],
  ) {
    super(message);
  }
}

type GitOut = { code: number; stdout: string; stderr: string };

export function git(cwd: string, args: string[], o: { env?: Record<string, string>; input?: string; ok?: boolean } = {}): Promise<GitOut> {
  return new Promise((resolve, reject) => {
    const p = spawn("git", args, {
      cwd,
      env: {
        ...process.env,
        GIT_TERMINAL_PROMPT: "0",
        GIT_AUTHOR_NAME: "cmux move",
        GIT_AUTHOR_EMAIL: "move@cmux.invalid",
        GIT_COMMITTER_NAME: "cmux move",
        GIT_COMMITTER_EMAIL: "move@cmux.invalid",
        // Fixed dates: the same files on the same commit give the same snapshot commit ids.
        GIT_AUTHOR_DATE: "2000-01-01T00:00:00Z",
        GIT_COMMITTER_DATE: "2000-01-01T00:00:00Z",
        ...o.env,
      },
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    p.stdout.on("data", (d) => (stdout += d));
    p.stderr.on("data", (d) => (stderr += d));
    p.on("error", reject);
    p.on("close", (code) => {
      if (code !== 0 && !o.ok) reject(new MoveError("git_failed", `git ${args[0]} failed: ${stderr.trim() || stdout.trim()}`));
      else resolve({ code: code ?? 1, stdout, stderr });
    });
    p.stdin.end(o.input ?? "");
  });
}

const line = (o: GitOut) => o.stdout.trim();

/** Untracked files that should not leave the computer: keys, tokens, env files. */
export function looksSecret(path: string): boolean {
  const name = basename(path).toLowerCase();
  if (name === ".env" || name.startsWith(".env.")) return !/\.(example|sample|template)$/.test(name);
  if (/^id_(rsa|dsa|ecdsa|ed25519)/.test(name)) return true;
  if (/\.(pem|key|p12|pfx|keystore|jks)$/.test(name)) return true;
  if ([".npmrc", ".netrc", ".pypirc", "credentials", "credentials.json", ".git-credentials", "secrets.json"].includes(name)) return true;
  return /(^|[-_.])(secret|secrets|token|tokens)([-_.]|$)/.test(name);
}

export type Snapshot = Omit<MoveGit, "bundle"> & { root: string; subdir: string };

/** Top of the repository that holds `cwd`, and `cwd` relative to it. */
export async function repoRoot(cwd: string): Promise<{ root: string; subdir: string }> {
  const top = await git(cwd, ["rev-parse", "--show-toplevel"], { ok: true });
  if (top.code !== 0) throw new MoveError("not_a_repo", `${cwd} is not in a git repository`);
  const prefix = line(await git(cwd, ["rev-parse", "--show-prefix"]));
  return { root: line(top), subdir: prefix.replace(/\/$/, "") };
}

/**
 * Capture the working tree as three commits without touching it: HEAD, the staged index, and
 * the files on disk (tracked changes, deletions, and untracked files .gitignore lets through).
 * Nothing in the folder, the index or the branch changes; only objects are written.
 */
export async function snapshot(cwd: string): Promise<Snapshot> {
  const { root, subdir } = await repoRoot(cwd);
  const headOut = await git(root, ["rev-parse", "--verify", "-q", "HEAD^{commit}"], { ok: true });
  if (headOut.code !== 0) throw new MoveError("no_commits", "the repository has no commit yet");
  const head = line(headOut);
  const br = await git(root, ["symbolic-ref", "-q", "--short", "HEAD"], { ok: true });
  const branch = br.code === 0 ? line(br) : null;

  const wt = await git(root, ["write-tree"], { ok: true });
  if (wt.code !== 0) throw new MoveError("unmerged", "the index has unmerged files; finish the merge first");
  const index = line(await git(root, ["commit-tree", line(wt), "-p", head, "-m", "cmux move: index"]));

  const untracked = (await git(root, ["ls-files", "--others", "--exclude-standard", "-z"])).stdout.split("\0").filter(Boolean);
  const skipped: string[] = [];
  const add: string[] = [];
  for (const f of untracked) {
    if (f.endsWith("/")) skipped.push(f); // a nested repository
    else if (looksSecret(f)) skipped.push(f);
    else if ((statSync(join(root, f), { throwIfNoEntry: false })?.size ?? 0) > MOVE_MAX_UNTRACKED_BYTES) skipped.push(f);
    else add.push(f);
  }
  const tmp = mkdtempSync(join(tmpdir(), "cmux-move-"));
  try {
    const realIndex = line(await git(root, ["rev-parse", "--path-format=absolute", "--git-path", "index"]));
    const env = { GIT_INDEX_FILE: join(tmp, "index") };
    if (existsSync(realIndex)) {
      copyFileSync(realIndex, env.GIT_INDEX_FILE);
      // The copy keeps the index's time. git reads a file whose time is not older than the index's, as it may have been
      // edited in the same tick; a copy that looks newer hid such an edit of the same length, and the move lost it.
      const { atime, mtimeMs } = statSync(realIndex);
      utimesSync(env.GIT_INDEX_FILE, atime, Math.floor(mtimeMs) / 1000);
    }
    await git(root, ["add", "-u", "--", "."], { env });
    if (add.length) await git(root, ["update-index", "--add", "-z", "--stdin"], { env, input: `${add.join("\0")}\0` });
    const tree = line(await git(root, ["write-tree"], { env }));
    const worktree = line(await git(root, ["commit-tree", tree, "-p", head, "-m", "cmux move: worktree"]));
    return { root, subdir, branch, head, index, worktree, tree, skipped };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

/** Mark a snapshot as the state both sides agree on (the base of the next move). */
export async function markSynced(root: string, s: Pick<MoveGit, "head" | "index" | "worktree">) {
  for (const k of ["head", "index", "worktree"] as const) await git(root, ["update-ref", `${REF}/${k}`, s[k]]);
}

/** Commits this side has that the other side may build on: the last synced state and HEAD. */
export async function haves(cwd: string): Promise<string[]> {
  const top = await git(cwd, ["rev-parse", "--show-toplevel"], { ok: true });
  if (top.code !== 0) return [];
  const root = line(top);
  const refs = (await git(root, ["for-each-ref", "--format=%(objectname)", `${REF}/head`, `${REF}/index`, `${REF}/worktree`])).stdout.split("\n");
  const head = await git(root, ["rev-parse", "--verify", "-q", "HEAD^{commit}"], { ok: true });
  return [...new Set([...refs, line(head)].filter((s) => /^[0-9a-f]{40,64}$/.test(s)))];
}

async function hasCommit(root: string, sha: string) {
  return /^[0-9a-f]{40,64}$/.test(sha) && (await git(root, ["cat-file", "-e", `${sha}^{commit}`], { ok: true })).code === 0;
}

/** The bundle being written in each repository. */
const bundling = new Map<string, Promise<unknown>>();

/**
 * Write a bundle with what the other side lacks, given the commits it has. Returns null when
 * it already has all three snapshot commits (a repeat move with nothing new).
 *
 * One at a time per repository: a bundle's refs have fixed names (the other side reads them), and a working chat's
 * checkpoint may still be writing its own when the chat moves. The first to end took the other's refs away.
 */
export async function makeBundle(s: Snapshot, otherHaves: string[], outPath: string): Promise<string | null> {
  const before = bundling.get(s.root) ?? Promise.resolve();
  const mine = before.catch(() => {}).then(() => writeBundle(s, otherHaves, outPath));
  bundling.set(s.root, mine);
  try {
    return await mine;
  } finally {
    if (bundling.get(s.root) === mine) bundling.delete(s.root);
  }
}

async function writeBundle(s: Snapshot, otherHaves: string[], outPath: string): Promise<string | null> {
  const bases: string[] = [];
  for (const h of otherHaves) if (await hasCommit(s.root, h)) bases.push(h);
  const tmpRefs: string[] = [];
  try {
    for (const k of ["head", "index", "worktree"] as const) {
      if (bases.includes(s[k])) continue;
      await git(s.root, ["update-ref", `${REF}/out/${k}`, s[k]]);
      tmpRefs.push(`${REF}/out/${k}`);
    }
    if (!tmpRefs.length) return null;
    const r = await git(s.root, ["bundle", "create", "-q", outPath, ...tmpRefs, ...bases.map((b) => `^${b}`)], { ok: true });
    if (r.code !== 0) {
      // Every ref is reachable from a base: the other side has it all.
      if (/empty bundle/i.test(r.stderr)) return null;
      throw new MoveError("git_failed", `git bundle failed: ${r.stderr.trim()}`);
    }
    return outPath;
  } finally {
    for (const r of tmpRefs) await git(s.root, ["update-ref", "-d", r], { ok: true });
  }
}

export type ApplyResult = {
  /** A commit holding the folder as it was (its parent is the old HEAD), kept when work done here was replaced; else null. */
  backupRef: string | null;
  changed: boolean;
};

/**
 * Make the repository at `root` equal a snapshot: branch and HEAD, the staged index, and the
 * files on disk, untracked ones included. Files .gitignore excludes are left alone.
 *
 * Unless `force`, it refuses (code "conflict", nothing changed) when the folder is not as the
 * last move left it: the person kept working here while the chat was away. With `force` that
 * work is replaced, and kept as a commit under refs/cmux/move/before/<time>.
 */
export async function applySnapshot(root: string, g: MoveGit, bundlePath: string | null, o: { force?: boolean } = {}): Promise<ApplyResult> {
  mkdirSync(root, { recursive: true });
  if ((await git(root, ["rev-parse", "--git-dir"], { ok: true })).code !== 0) await git(root, ["init", "-q"]);
  if (bundlePath) await git(root, ["fetch", "-q", "--no-tags", bundlePath, `+${REF}/out/*:${REF}/in/*`]);
  try {
    for (const k of ["head", "index", "worktree"] as const)
      if (!(await hasCommit(root, g[k]))) throw new MoveError("missing_objects", `the copy lacks commit ${g[k].slice(0, 12)} (${k})`);

    const hasHead = (await git(root, ["rev-parse", "--verify", "-q", "HEAD^{commit}"], { ok: true })).code === 0;
    let backupRef: string | null = null;
    let changed = true;
    if (hasHead) {
      const cur = await snapshot(root);
      changed = cur.tree !== g.tree || cur.head !== g.head || cur.index !== g.index || cur.branch !== g.branch;
      const moved = cur.tree !== g.tree || cur.head !== g.head ? await divergedFiles(root, cur, g) : null;
      if (moved) {
        if (!o.force) throw new MoveError("conflict", `this folder changed since the chat left it: ${moved.slice(0, 5).join(", ") || "the branch moved"}`, moved);
        backupRef = `${REF}/before/${new Date().toISOString().replace(/[^0-9]/g, "").slice(0, 17)}`;
        await git(root, ["update-ref", backupRef, cur.worktree]);
      }
      // Put every file on disk (untracked ones too) into the index, so the checkout below
      // removes the ones the snapshot does not have.
      if (changed) await git(root, ["read-tree", cur.worktree]);
    }
    if (changed) {
      if (g.branch) {
        await git(root, ["update-ref", `refs/heads/${g.branch}`, g.head]);
        await git(root, ["symbolic-ref", "HEAD", `refs/heads/${g.branch}`]);
      } else await git(root, ["update-ref", "--no-deref", "HEAD", g.head]);
      await git(root, ["read-tree", "--reset", "-u", g.worktree]);
      await git(root, ["read-tree", g.index]);
      await git(root, ["update-index", "-q", "--refresh"], { ok: true });
    }
    await markSynced(root, g);
    return { backupRef, changed };
  } finally {
    for (const k of ["head", "index", "worktree"]) await git(root, ["update-ref", "-d", `${REF}/in/${k}`], { ok: true });
  }
}

/**
 * Files that differ between the folder now and the state the last move left, or null when the
 * folder is as the last move left it (so applying loses nothing).
 */
async function divergedFiles(root: string, cur: Snapshot, incoming: MoveGit): Promise<string[] | null> {
  const synced = async (k: string) => line(await git(root, ["rev-parse", "--verify", "-q", `${REF}/${k}^{commit}`], { ok: true }));
  const sHead = await synced("head");
  const sWork = await synced("worktree");
  if (sHead && sWork) {
    const sTree = line(await git(root, ["rev-parse", `${sWork}^{tree}`]));
    if (sTree === cur.tree && sHead === cur.head) return null;
    const files = (await git(root, ["diff", "--name-only", sWork, cur.worktree])).stdout.split("\n").filter(Boolean);
    return files;
  }
  // Never synced with this folder: safe only when it is clean and the snapshot builds on its HEAD.
  const headTree = line(await git(root, ["rev-parse", `${cur.head}^{tree}`]));
  const dirty = (await git(root, ["diff", "--name-only", cur.head, cur.worktree])).stdout.split("\n").filter(Boolean);
  if (headTree !== cur.tree) return dirty;
  const ff = (await git(root, ["merge-base", "--is-ancestor", cur.head, incoming.head], { ok: true })).code === 0;
  return ff ? null : [];
}

// ---------- chunks ----------

/** Where chunks go and come from: the control plane's blob routes. */
export interface BlobIO {
  missing(shas: string[]): Promise<string[]>;
  put(sha: string, data: Uint8Array): Promise<void>;
  get(sha: string): Promise<Uint8Array>;
}

export const sha256 = (d: Uint8Array) => createHash("sha256").update(d).digest("hex");

async function* chunks(path: string): AsyncGenerator<Uint8Array> {
  const f = await open(path, "r");
  try {
    for (;;) {
      const buf = new Uint8Array(MOVE_CHUNK_BYTES);
      const { bytesRead } = await f.read(buf, 0, MOVE_CHUNK_BYTES, null);
      if (!bytesRead) return;
      yield buf.subarray(0, bytesRead);
    }
  } finally {
    await f.close();
  }
}

/** Chunk requests in flight at once: enough to hide each round trip, few enough not to starve the move's other calls. */
export const MOVE_PARALLEL = 6;

/** `fn` over `items`, at most `limit` at a time; the results in order. The first failure stops starting new ones and is thrown. */
export async function pool<T, R>(items: readonly T[], limit: number, fn: (item: T, index: number) => Promise<R>): Promise<R[]> {
  const out = new Array<R>(items.length);
  let next = 0;
  let failed = false;
  const worker = async () => {
    while (!failed && next < items.length) {
      const i = next++;
      try {
        out[i] = await fn(items[i]!, i);
      } catch (e) {
        failed = true;
        throw e;
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return out;
}

/** The sha-256 of each chunk of a file, in order. */
async function chunkShas(path: string): Promise<string[]> {
  const shas: string[] = [];
  for await (const c of chunks(path)) shas.push(sha256(c));
  return shas;
}

/**
 * Upload files as chunks, sending only the ones the store lacks. One `missing` question covers
 * every file, and the chunks go several at a time, so a move with a transcript and its side files
 * costs a few round trips, not a few per file and chunk.
 */
export async function uploadFiles(io: BlobIO, paths: string[]): Promise<BlobRef[]> {
  const sizes = paths.map((p) => {
    const size = statSync(p).size;
    if (size > MOVE_MAX_BYTES) throw new MoveError("too_big", `${basename(p)} is ${Math.round(size / 1e6)} MB; a move carries at most ${MOVE_MAX_BYTES / 1024 / 1024} MiB`);
    return size;
  });
  const shas = await pool(paths, MOVE_PARALLEL, (p) => chunkShas(p));
  const need = new Set(await io.missing([...new Set(shas.flat())]));
  // Where to read each missing chunk: the first place it occurs.
  const jobs: { path: string; index: number; sha: string }[] = [];
  shas.forEach((list, f) =>
    list.forEach((sha, index) => {
      if (need.delete(sha)) jobs.push({ path: paths[f]!, index, sha });
    }),
  );
  const open_ = new Map<string, Promise<Awaited<ReturnType<typeof open>>>>();
  try {
    await pool(jobs, MOVE_PARALLEL, async (j) => {
      if (!open_.has(j.path)) open_.set(j.path, open(j.path, "r"));
      const f = await open_.get(j.path)!;
      const buf = new Uint8Array(MOVE_CHUNK_BYTES);
      const { bytesRead } = await f.read(buf, 0, MOVE_CHUNK_BYTES, j.index * MOVE_CHUNK_BYTES);
      const data = buf.subarray(0, bytesRead);
      // The file changed since it was hashed: a chunk stored under the wrong name would corrupt the copy.
      if (sha256(data) !== j.sha) throw new MoveError("git_failed", `${basename(j.path)} changed while it was being copied`);
      await io.put(j.sha, data);
    });
  } finally {
    for (const p of open_.values()) await p.then((f) => f.close(), () => {});
  }
  return paths.map((_, i) => ({ size: sizes[i]!, chunks: shas[i]! }));
}

/** Upload a file as chunks, sending only the ones the store lacks. */
export async function uploadFile(io: BlobIO, path: string): Promise<BlobRef> {
  return (await uploadFiles(io, [path]))[0]!;
}

export async function downloadFile(io: BlobIO, ref: BlobRef, dest: string): Promise<void> {
  mkdirSync(dirname(dest), { recursive: true });
  const f = await open(`${dest}.part`, "w");
  try {
    for (const sha of ref.chunks) {
      const d = await io.get(sha);
      if (sha256(d) !== sha) throw new MoveError("missing_objects", `chunk ${sha.slice(0, 12)} is damaged`);
      await f.write(d);
    }
  } finally {
    await f.close();
  }
  renameSync(`${dest}.part`, dest);
}

// ---------- transcripts ----------

/** Where `agent` keeps its files: the folder it was given (`own`: CLAUDE_CONFIG_DIR, CODEX_HOME), else its usual one under `home`. */
export function agentDir(agent: AgentKind, home: string, own?: string): string {
  return own ?? join(home, agent === "codex" ? ".codex" : ".claude");
}

/** Claude Code keeps a session at <~/.claude or its own folder>/projects/<cwd, every non-alphanumeric as "-">/<id>.jsonl. */
export function claudeProjectDir(home: string, cwd: string, own?: string) {
  return join(agentDir("claude", home, own), "projects", cwd.replace(/[^a-zA-Z0-9]/g, "-"));
}

function walk(dir: string, out: string[] = []): string[] {
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, e.name);
    if (e.isDirectory()) walk(p, out);
    else if (e.isFile()) out.push(p);
  }
  return out;
}

export type LocalTranscriptFile = { kind: "session" | "aux"; rel: string; abs: string };

/** The files a harness wrote for a session: its transcript and, for Claude, its side folder. Nothing else of its folder. */
export function findTranscript(agent: AgentKind, home: string, cwd: string, sessionId: string, own?: string): LocalTranscriptFile[] {
  if (!/^[A-Za-z0-9._-]+$/.test(sessionId)) return [];
  if (agent === "claude") {
    const projects = join(agentDir(agent, home, own), "projects");
    let dir = claudeProjectDir(home, cwd, own);
    if (!existsSync(join(dir, `${sessionId}.jsonl`))) {
      // The harness may have named the folder from another spelling of the path (a symlink).
      const hit = existsSync(projects) ? readdirSync(projects).find((d) => existsSync(join(projects, d, `${sessionId}.jsonl`))) : undefined;
      if (!hit) return [];
      dir = join(projects, hit);
    }
    const out: LocalTranscriptFile[] = [{ kind: "session", rel: `${sessionId}.jsonl`, abs: join(dir, `${sessionId}.jsonl`) }];
    const side = join(dir, sessionId);
    if (existsSync(side)) for (const abs of walk(side)) out.push({ kind: "aux", rel: relative(dir, abs).split(sep).join("/"), abs });
    return out;
  }
  if (agent === "codex") {
    const sessions = join(agentDir(agent, home, own), "sessions");
    if (!existsSync(sessions)) return [];
    return walk(sessions)
      .filter((p) => p.endsWith(`-${sessionId}.jsonl`))
      .map((abs) => ({ kind: "session" as const, rel: relative(sessions, abs).split(sep).join("/"), abs }));
  }
  return [];
}

/**
 * The project folder Claude Code reads a session of `cwd` from. Claude names it from its working directory as the
 * OS reports it, the real path: on macOS a chat started in /tmp/x runs in /private/tmp/x, so its folder is
 * -private-tmp-x, not -tmp-x. findTranscript already looks past that spelling when the chat goes up; Bring Back
 * wrote under the given one, so the local Claude resumed the file from before the move and never read the Cloud
 * copy. A folder that already holds this session wins; else the real path of cwd.
 */
export function claudeRestoreDir(home: string, cwd: string, sessionFile?: string, own?: string): string {
  const projects = join(agentDir("claude", home, own), "projects");
  if (sessionFile && existsSync(projects)) {
    const hit = readdirSync(projects).find((d) => existsSync(join(projects, d, sessionFile)));
    if (hit) return join(projects, hit);
  }
  let real = cwd;
  try {
    real = realpathSync(cwd);
  } catch {
    // A folder that is not here yet keeps its given spelling.
  }
  return claudeProjectDir(home, real, own);
}

/** Where a transcript file belongs for a session that runs in `cwd` under `home`. */
export function transcriptDest(agent: AgentKind, home: string, cwd: string, rel: string, sessionFile?: string, own?: string): string {
  if (isAbsolute(rel) || rel.split("/").some((p) => p === ".." || p === "")) throw new MoveError("git_failed", `bad transcript path ${rel}`);
  return agent === "codex" ? join(agentDir(agent, home, own), "sessions", rel) : join(claudeRestoreDir(home, cwd, sessionFile, own), rel);
}

export async function uploadTranscript(io: BlobIO, files: LocalTranscriptFile[]): Promise<MoveTranscriptFile[]> {
  const blobs = await uploadFiles(io, files.map((f) => f.abs));
  return files.map((f, i) => ({ kind: f.kind, rel: f.rel, blob: blobs[i]! }));
}

/** Write the transcript where the harness will look. A different file already there is kept as `.before-cloud-copy`. */
export async function restoreTranscript(io: BlobIO, agent: AgentKind, home: string, cwd: string, files: MoveTranscriptFile[], own?: string): Promise<string[]> {
  const written: string[] = [];
  // Every file of a Claude session goes in one project folder: the one its .jsonl belongs in.
  const sessionFile = files.find((f) => f.kind === "session")?.rel;
  for (const f of files) {
    const dest = transcriptDest(agent, home, cwd, f.rel, sessionFile, own);
    const parent = dirname(dest);
    mkdirSync(parent, { recursive: true });
    // Each restore owns its partial download. Keep it on the destination filesystem for the final rename.
    const staging = mkdtempSync(join(parent, ".cmux-incoming-"));
    try {
      const incoming = join(staging, "transcript");
      await downloadFile(io, f.blob, incoming);
      if (existsSync(dest)) {
        const previous = readFileSync(dest);
        if (previous.equals(readFileSync(incoming))) continue;
        // Publish the backup without moving the live transcript out from under another reader.
        const backup = join(staging, "backup");
        writeFileSync(backup, previous, { mode: 0o600 });
        renameSync(backup, `${dest}.before-cloud-copy`);
      }
      renameSync(incoming, dest);
      written.push(dest);
    } finally {
      rmSync(staging, { recursive: true, force: true });
    }
  }
  return written;
}

/** A scratch folder for bundles; the caller removes it. */
export function scratchDir(): string {
  return mkdtempSync(join(tmpdir(), "cmux-move-"));
}

export function writeJson(path: string, v: unknown) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, JSON.stringify(v));
}
