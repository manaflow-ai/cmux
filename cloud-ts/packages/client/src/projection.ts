import { execFile } from "node:child_process";
import {
  closeSync,
  constants,
  fstatSync,
  lstatSync,
  openSync,
  readFileSync,
  readSync,
  readlinkSync,
  realpathSync,
  type Stats,
  type FSWatcher,
  watch,
} from "node:fs";
import { lstat, readdir } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve, sep } from "node:path";
import type { FromControl } from "@cloud-ts/protocol";
import type {
  FolderProjection,
  ProjectedEntry,
  ProjectionAsk,
  ProjectionBulk,
  ProjectionErrorCode,
  ProjectionFetch,
  ProjectionListing,
  ProjectionWalk,
  ProjectionChanged,
  ProjectionChanges,
} from "@cloud-ts/protocol/ext/folder";
import {
  FOLDER_NS,
  PROJECTION_BULK_FILE_BYTES,
  PROJECTION_BULK_FILES,
  PROJECTION_FORGOT_PATHS,
  PROJECTION_LIST_ENTRIES,
  PROJECTION_READ_BYTES,
  PROJECTION_CHANGED_DIRS,
  folderHome,
} from "@cloud-ts/protocol/ext/folder";
import type { CloudClient, LiveSocket } from "./index.ts";

// This computer's half of a projected folder (protocol/src/ext/folder.ts): a folder too big to
// copy is served to its chat's machine as the machine reads it. Nothing is walked up front: a
// directory is listed when the machine first opens it, a file is read when the machine first
// reads it. Nothing is ever written here.
//
// The folder is watched from the first time the machine asks what changed (`changes`): the
// directories the machine was sent, and that changed since, are named, and the machine reads
// them again. So a file made, edited, renamed or deleted here shows there within a few seconds.
//
// What a machine may see is exactly what is inside the folder:
// - a path is plain names from the folder down (no empty part, ".", ".." or NUL), resolved
//   here, never by the machine;
// - the directory that holds the asked name must really be inside the folder (`realpath`), so
//   no link on the way leads out; a link itself is served as a link (its target text), never
//   followed, and a file is opened with O_NOFOLLOW;
// - only files, directories and links are listed (no sockets, devices or pipes), and files and
//   directories whose names say they hold a credential are left out, as a copied folder leaves
//   them here, unless git tracks them (a copied folder brings those too, and `git status` stays clean).
//
// One thing outside the folder is served, because git in the folder is nothing without it: the
// repository of a linked worktree (`git worktree add`). There `.git` is a file that names a
// directory of this computer, which no machine has. The machine is shown a `.git` directory
// instead, made of the worktree's own git directory over the repository's (`gitLayers`): git
// on the machine finds a whole repository, and what it writes stays on the machine. That holds
// for the folder itself and for every worktree inside it: a folder that holds many worktrees of
// one repository (where a person starts their agents, each making its own) is a folder of
// working repositories on the machine too, not of `.git` files naming paths it does not have.

export class ProjectionError extends Error {
  constructor(
    readonly code: ProjectionErrorCode,
    message?: string,
  ) {
    super(message ?? code);
  }
}

/** Files left on this computer: their names say they hold a credential. */
export function projectionHides(name: string): boolean {
  const n = name.toLowerCase();
  if (n === ".ds_store") return true;
  if (n === ".env" || n.startsWith(".env.")) return !/\.(example|sample|template)$/.test(n);
  if (/^id_(rsa|dsa|ecdsa|ed25519)/.test(n)) return true;
  if (/\.(pem|key|p12|pfx|keystore|jks)$/.test(n)) return true;
  return [".npmrc", ".netrc", ".pypirc", "credentials", "credentials.json", ".git-credentials", "secrets.json"].includes(n);
}

/**
 * Directories a listing does not run ahead into: they are listed when the machine opens them.
 * Once the machine is inside one (it asked for it, or for something below it), everything below
 * comes along like anywhere else: a `dist` or a `node_modules` nested in `node_modules` is not
 * one more question each.
 */
const HEAVY = new Set(["node_modules", ".git", "target", "dist", "build", "out", ".next", ".turbo", ".cache", "DerivedData", "Pods", ".build", ".venv", "venv", "__pycache__", ".gradle"]);

function entryOf(name: string, st: Stats, dir: string): ProjectedEntry | null {
  const base = { n: name, m: st.mode & 0o7777, mt: Math.floor(st.mtimeMs) };
  if (st.isDirectory()) return { ...base, t: "d", s: 0 };
  if (st.isFile()) return { ...base, t: "f", s: st.size };
  if (st.isSymbolicLink()) {
    try {
      const l = readlinkSync(join(dir, name));
      return { ...base, t: "l", s: Buffer.byteLength(l), l };
    } catch {
      return null;
    }
  }
  return null;
}

/** What `gitdir: …` in a `.git` file names: the worktree's own git directory, and the repository's when it has one apart. */
function gitLayersOf(root: string): string[] | null {
  try {
    const dot = join(root, ".git");
    const st = lstatSync(dot, { throwIfNoEntry: false });
    if (!st?.isFile() || st.size > 4096) return null;
    const m = /^gitdir: (.+?)\r?\n?$/.exec(readFileSync(dot, "utf8"));
    if (!m) return null;
    const own = realpathSync(isAbsolute(m[1]!) ? m[1]! : resolve(root, m[1]!));
    if (!lstatSync(own).isDirectory()) return null;
    // A linked worktree's directory says where the repository is; a submodule's is the whole of it.
    const said = lstatSync(join(own, "commondir"), { throwIfNoEntry: false })?.isFile() ? readFileSync(join(own, "commondir"), "utf8").trim() : "";
    if (!said) return null;
    const common = realpathSync(isAbsolute(said) ? said : resolve(own, said));
    return common === own || !lstatSync(common).isDirectory() ? null : [own, common];
  } catch {
    return null;
  }
}
/** Names in a worktree's git directory that only say where this computer keeps things. */
const GIT_OWN_HIDDEN = new Set(["commondir", "gitdir"]);
/** The repository's record of its worktrees: the machine has the one, as its `.git`. */
const GIT_COMMON_HIDDEN = new Set(["worktrees"]);

/** A repository's `config` bigger than this is served as it is. */
const GIT_CONFIG_MAX = 4 * 1024 * 1024;
/**
 * A repository's `config` as a machine is shown it: without what names a program only this computer has. A remote's
 * `vcs` names a remote helper (`git-remote-<vcs>`, a gate installed here): on the machine, which has no such program,
 * every fetch and push of that remote failed ("'remote-ghgate' is not a git command"), where git without it talks to
 * the remote's URL itself. Null when nothing is left out.
 */
export function machineGitConfig(text: string): string | null {
  let remote = false;
  let changed = false;
  const out: string[] = [];
  for (const line of text.split("\n")) {
    const head = /^\s*\[\s*([^\]\s"]+)/.exec(line);
    if (head) remote = head[1]!.toLowerCase() === "remote";
    else if (remote && /^\s*vcs\s*=/i.test(line)) {
      changed = true;
      continue;
    }
    out.push(line);
  }
  return changed ? out.join("\n") : null;
}
/**
 * A file git is still writing in a repository of this computer (`.tmp-<pid>-pack-…` of a repack, `tmp_pack_…` and
 * `tmp_obj_…` of a fetch): never shown to the machine. git renames or deletes it when done, so the machine held a name
 * for bytes that were no longer there: a push there mapped `.tmp-…-pack-….pack` (its `.idx` ends like an index) and
 * died of SIGBUS reading it (2026-12-07).
 */
export const gitTempName = (name: string) => name.startsWith(".tmp-") || name.startsWith("tmp_pack_") || name.startsWith("tmp_obj_") || name.startsWith("tmp_idx_");
const inGitTemp = (rel: string) => {
  const at = gitSplit(rel);
  return at !== null && at.inner.length > 0 && at.inner[0] === "objects" && at.inner.some(gitTempName);
};
/** Whether `rel` is a repository's own `config` (`.git/config`, in the folder or below it). */
const isGitConfig = (rel: string) => {
  const at = gitSplit(rel);
  return at !== null && at.inner.length === 1 && at.inner[0] === "config";
};

const badPart = (p: string) => !p || p === "." || p === ".." || p.includes("\0") || p.includes("/");
/** Where `.git` is in `rel`: the directory that holds it, and the names below it; null when no part of `rel` is `.git`. */
function gitSplit(rel: string): { base: string; inner: string[] } | null {
  if (!rel) return null;
  const parts = rel.split("/");
  const i = parts.indexOf(".git");
  return i < 0 ? null : { base: parts.slice(0, i).join("/"), inner: parts.slice(i + 1) };
}
/** Directories whose `.git` was looked at, remembered; past this the memory starts over. */
const LAYERS_MAX = 10_000;

/** One folder of this computer, as a machine may read it. */
/** How many levels above an asked directory a listing answer looks for more to bring along. */
const CLIMB = 4;
/** Stats of one directory's entries in flight at once, and directories listed side by side in one answer. */
const STAT_PARALLEL = 256;
const DIR_PARALLEL = 48;
/** Directories remembered as sent; past this the memory starts over (a later answer may then carry one twice). */
const SENT_MAX = 400_000;
/** This many questions for such directories within this long: the machine is walking everything. */
const SCAN_ASKS = 3;
const SCAN_MS = 20_000;
/** The most directories of tracked files the folder's own listing brings, and how long git is waited for to name them. */
const TRACKED_DIRS = 8000;
const TRACKED_MS = 2000;
/** How long an answer is filled past the asked directory before it goes as it is. */
const PROJECTION_FILL_MS = 1200;
/** Initial listing cap for a non-git parent folder (e.g. a directory holding dozens of worktrees): fast startup without stalling 1.2 s. */
const PROJECTION_ROOT_FILL_MS = 300;
/** Short TTL for shared common `.git` layer directory listings across many linked worktrees pointing to the same repo. */
const GIT_COMMON_CACHE_MS = 5000;
const GIT_COMMON_CACHE_MAX = 25_000;
type Filled = { dirs: Record<string, ProjectedEntry[]>; next?: string; nextEntries?: ProjectedEntry[] };
/** Changed directories remembered between two questions at most; past it the next answer says `all`. */
const CHANGED_MAX = 50_000;
const inHeavy = (rel: string) => rel.split("/").some((p) => HEAVY.has(p));

export class ProjectionSource {
  readonly root: string;
  readonly name: string;
  /** Counted for the log: listings, directories listed, reads, bytes read. */
  readonly stats = { lists: 0, dirs: 0, reads: 0, bytes: 0, refused: 0, ready: 0, bulks: 0, tracked: 0 };
  /** Credential-named files that were listed after all, by full path: git tracks them. */
  private readonly shown = new Set<string>();
  /** Set to hear of every listing (`CMUX_CLOUD_V2_PROJECTION_TRACE`). */
  trace?: (line: string) => void;

  /**
   * By the path of a directory from the folder ("" for the folder itself): for a linked worktree, the real
   * directories its `.git` is shown from, the worktree's own first (HEAD, index) and the repository's second
   * (objects, refs, config); null for any other directory. Looked at again each time the directory is listed.
   */
  private readonly gitLayers = new Map<string, string[] | null>();

  constructor(cwd: string) {
    this.root = realpathSync(resolve(cwd));
    if (!lstatSync(this.root).isDirectory()) throw new ProjectionError("ENOTDIR", `${cwd} is not a folder`);
    this.name = basename(resolve(cwd));
    this.gitLayers.set("", gitLayersOf(this.root));
  }

  /** The layers of the directory `base` (a path from the folder with no `.git` in it), looked at again when `fresh`. */
  private layersAt(base: string, fresh = false): string[] | null {
    if (!fresh && this.gitLayers.has(base)) return this.gitLayers.get(base)!;
    let layers: string[] | null = null;
    try {
      const dir = base ? this.locate(base).full : this.root;
      // Only a directory that is where its name says: never one reached through a link.
      if (realpathSync(dir) === dir) layers = gitLayersOf(dir);
    } catch {}
    if (this.gitLayers.size > LAYERS_MAX) this.gitLayers.clear();
    this.gitLayers.set(base, layers);
    return layers;
  }

  /** The real directories `rel` (a `.git` or below one) is shown from, when that `.git` is put together here. */
  private gitDirs(rel: string): string[] | null {
    const at = gitSplit(rel);
    const layers = at && this.layersAt(at.base);
    if (!at || !layers) return null;
    const parts = at.inner;
    if (parts.some(badPart)) return [];
    const out: string[] = [];
    layers.forEach((layer, i) => {
      if (parts.length && (i === 0 ? GIT_OWN_HIDDEN : GIT_COMMON_HIDDEN).has(parts[0]!)) return;
      const d = join(layer, ...parts);
      try {
        // No link on the way: the directory is where its name says, inside the git directory.
        if (realpathSync(d) === d && lstatSync(d).isDirectory()) out.push(d);
      } catch {}
    });
    return out;
  }

  /** One directory's entries by its path from the folder. */
  private async listAt(rel: string, fresh = false): Promise<ProjectedEntry[]> {
    if (inGitTemp(rel)) throw new ProjectionError("ENOENT");
    const raw = await this.listAtRaw(rel, fresh);
    const g = gitSplit(rel);
    // In a repository's objects: what git is still writing is left out.
    const entries = g && g.inner[0] === "objects" ? raw.filter((e) => !gitTempName(e.n)) : raw;
    if (g?.inner.length !== 0) return entries;
    // A repository's own directory: its `config` has the size it is served with.
    return entries.map((e) => {
      if (e.n !== "config" || e.t !== "f") return e;
      const shown = this.shownConfig(`${rel}/config`);
      return shown ? { ...e, s: shown.length } : e;
    });
  }

  /**
   * Short-lived cache for shared common `.git` layer directories (`layers[1]`): a parent folder with dozens of linked
   * worktrees exposes the exact same common `.git` directory inside every worktree, so a walk (`find`) would otherwise
   * re-stat tens of thousands of identical `.git` entries once per worktree. Bypassed on `listOnly`.
   */
  private readonly gitCommonCache = new Map<string, { at: number; entries: ProjectedEntry[] }>();
  private readonly gitCommonPending = new Map<string, Promise<ProjectedEntry[]>>();

  private listGitCommon(dir: string, fresh: boolean): Promise<ProjectedEntry[]> {
    const now = performance.now();
    if (!fresh) {
      const hit = this.gitCommonCache.get(dir);
      if (hit && now - hit.at < GIT_COMMON_CACHE_MS) return Promise.resolve(hit.entries);
      const pending = this.gitCommonPending.get(dir);
      if (pending) return pending;
    } else {
      this.gitCommonCache.delete(dir);
    }
    const p = this.listOne(dir, true).then((entries) => {
      if (this.gitCommonCache.size >= GIT_COMMON_CACHE_MAX) this.gitCommonCache.clear();
      this.gitCommonCache.set(dir, { at: performance.now(), entries });
      return entries;
    });
    this.gitCommonPending.set(dir, p);
    p.finally(() => {
      if (this.gitCommonPending.get(dir) === p) this.gitCommonPending.delete(dir);
    }).catch(() => {});
    return p;
  }

  /** The bytes of a repository's `config` as the machine is shown them; null when that is the file as it is. */
  private shownConfig(rel: string): Buffer | null {
    try {
      const at = this.locate(rel);
      const st = lstatSync(at.full);
      if (!st.isFile() || st.size > GIT_CONFIG_MAX) return null;
      const key = `${at.full}:${st.size}:${st.mtimeMs}`;
      if (this.configs.key !== key) {
        const text = machineGitConfig(readFileSync(at.full, "utf8"));
        this.configs = { key, bytes: text === null ? null : Buffer.from(text) };
      }
      return this.configs.bytes;
    } catch {
      return null;
    }
  }
  /** The last `config` looked at: git reads one repository's again and again. */
  private configs: { key: string; bytes: Buffer | null } = { key: "", bytes: null };

  private async listAtRaw(rel: string, fresh = false): Promise<ProjectedEntry[]> {
    const layers = this.gitDirs(rel);
    if (!layers) {
      const entries = await this.listOne(rel ? join(this.root, ...rel.split("/")) : this.root);
      // A directory with a `.git` file in it (the folder itself, or a worktree inside it): look again at what that `.git` is.
      if (gitSplit(rel)) return entries;
      if (!entries.some((e) => e.n === ".git" && e.t === "f")) {
        if (this.gitLayers.get(rel)) this.gitLayers.set(rel, null);
        return entries;
      }
      const own = this.layersAt(rel, true);
      if (!own) return entries;
      const st = lstatSync(own[0]!);
      return entries.map((e) => (e.n === ".git" ? { n: ".git", t: "d", m: st.mode & 0o7777, s: 0, mt: Math.floor(st.mtimeMs) } : e));
    }
    if (!layers.length) throw new ProjectionError("ENOENT");
    const at = gitSplit(rel)!;
    const top = at.inner.length === 0;
    const own = this.layersAt(at.base)![0];
    const seen = new Set<string>();
    const out: ProjectedEntry[] = [];
    for (const d of layers) {
      const hidden = !top ? null : d === own ? GIT_OWN_HIDDEN : GIT_COMMON_HIDDEN;
      const listed = d === own ? await this.listOne(d, true) : await this.listGitCommon(d, fresh);
      for (const e of listed) {
        if (seen.has(e.n) || hidden?.has(e.n)) continue;
        seen.add(e.n);
        out.push(e);
      }
    }
    return out;
  }

  /** `home`: the person's home directory, which `home` in the answer is the folder's path from. */
  projection(home = homedir()): FolderProjection {
    const st = lstatSync(this.root);
    // A folder on a disk that takes `README` for `readme` (macOS's default): the machine looks names up the same way.
    let fold = false;
    try {
      const other = this.root === this.root.toUpperCase() ? this.root.toLowerCase() : this.root.toUpperCase();
      fold = other !== this.root && lstatSync(other).ino === st.ino;
    } catch {}
    let from: string | undefined;
    try {
      from = folderHome(this.root, realpathSync(home));
    } catch {}
    return { v: 1, name: this.name, ...(from ? { home: from } : {}), root: { n: "", t: "d", m: st.mode & 0o7777, s: 0, mt: Math.floor(st.mtimeMs) }, ...(fold ? { fold: true } : {}) };
  }

  /** The real path of `path` (from the folder), refusing anything that is not inside the folder. */
  private locate(path: string): { dir: string; name: string; full: string } {
    if (typeof path !== "string" || path.length > 16_384) throw new ProjectionError("ENOENT");
    if (path === "") return { dir: this.root, name: "", full: this.root };
    const parts = path.split("/");
    // A directory whose name says it holds a credential is passed only when it was listed (git tracks what is in it).
    if (parts.some(badPart) || parts.slice(0, -1).some((p, i) => projectionHides(p) && !this.shown.has(join(this.root, ...parts.slice(0, i + 1))))) {
      this.stats.refused++;
      throw new ProjectionError("ENOENT");
    }
    const g = gitSplit(path);
    const layers = g && this.layersAt(g.base);
    const name = parts.pop()!;
    if (g && layers) {
      // A worktree's `.git`, put together here: the first of its directories that has the name.
      if (!g.inner.length) return { dir: g.base ? this.locate(g.base).full : this.root, name, full: layers[0]! };
      const dirs = this.gitDirs(parts.join("/")) ?? [];
      const top = g.inner.length === 1;
      const found = dirs.filter((d) => !(top && (d === layers[0] ? GIT_OWN_HIDDEN : GIT_COMMON_HIDDEN).has(name)));
      const dir = found.find((d) => lstatSync(join(d, name), { throwIfNoEntry: false }));
      if (!dir || projectionHides(name)) {
        if (projectionHides(name)) this.stats.refused++;
        throw new ProjectionError("ENOENT");
      }
      return { dir, name, full: join(dir, name) };
    }
    let dir: string;
    try {
      // Links on the way are resolved here; the result must still be inside the folder.
      dir = parts.length ? realpathSync(join(this.root, ...parts)) : this.root;
    } catch {
      throw new ProjectionError("ENOENT");
    }
    if (dir !== this.root && !dir.startsWith(this.root + sep)) {
      this.stats.refused++;
      throw new ProjectionError("ENOENT");
    }
    // The machine walks its own copy of the listing, where a link is a link: a path through
    // one never comes here. A directory reached through a link is refused all the same.
    if (parts.length && dir !== join(this.root, ...parts)) {
      this.stats.refused++;
      throw new ProjectionError("ENOENT");
    }
    const full = join(dir, name);
    if (projectionHides(name) && !this.shown.has(full)) {
      this.stats.refused++;
      throw new ProjectionError("ENOENT");
    }
    return { dir, name, full };
  }

  /** Cached check for whether `dir` sits inside a git repository, avoiding `git` spawns in non-git folders. */
  private readonly gitRepoCache = new Map<string, boolean>();
  private inGitRepo(dir: string): boolean {
    const visited: string[] = [];
    let cur = dir;
    let found = false;
    for (;;) {
      const cached = this.gitRepoCache.get(cur);
      if (cached !== undefined) {
        found = cached;
        break;
      }
      visited.push(cur);
      if (lstatSync(join(cur, ".git"), { throwIfNoEntry: false })) {
        found = true;
        break;
      }
      const parent = dirname(cur);
      if (parent === cur) {
        found = false;
        break;
      }
      cur = parent;
    }
    if (this.gitRepoCache.size > LAYERS_MAX) this.gitRepoCache.clear();
    for (const d of visited) this.gitRepoCache.set(d, found);
    return found;
  }

  /** Which of `names` in `dir` git tracks (files or directories holding tracked files), checked in one batched `git` call. */
  private trackedBatch(dir: string, names: string[]): Promise<Set<string>> {
    const check = names.filter((n) => n.toLowerCase() !== ".ds_store");
    if (!check.length || !this.inGitRepo(dir)) return Promise.resolve(new Set());
    const runChunk = (chunk: string[]) =>
      new Promise<string[]>((done) =>
        execFile("git", ["--literal-pathspecs", "-C", dir, "ls-files", "-z", "--", ...chunk], { timeout: 3000, maxBuffer: 16 * 1024 * 1024 }, (err, out) => {
          if (err || typeof out !== "string" || !out) return done([]);
          done(out.split("\0").filter(Boolean));
        }),
      );
    if (check.length <= 128) {
      return runChunk(check).then((paths) => {
        const hit = new Set<string>();
        for (const p of paths) {
          const slash = p.indexOf("/");
          hit.add(slash >= 0 ? p.slice(0, slash) : p);
        }
        return hit;
      });
    }
    return (async () => {
      const hit = new Set<string>();
      for (let i = 0; i < check.length; i += 128) {
        for (const p of await runChunk(check.slice(i, i + 128))) {
          const slash = p.indexOf("/");
          hit.add(slash >= 0 ? p.slice(0, slash) : p);
        }
      }
      return hit;
    })();
  }

  /**
   * One directory's entries. The stats run side by side off this thread: one after another on
   * it, a walk of a big tree spent nearly all its time here (and the bridge's other work waited).
   */
  private async listOne(full: string, inGit = false): Promise<ProjectedEntry[]> {
    let names: string[];
    try {
      names = await readdir(full);
    } catch (e) {
      const code = (e as NodeJS.ErrnoException).code;
      throw new ProjectionError(code === "ENOENT" ? "ENOENT" : code === "ENOTDIR" ? "ENOTDIR" : code === "EACCES" || code === "EPERM" ? "EACCES" : "EIO");
    }
    const visible: string[] = [];
    const hidden: string[] = [];
    for (const n of names) {
      if (n.includes("\0")) continue;
      if (projectionHides(n)) {
        if (!inGit && n.toLowerCase() !== ".ds_store") hidden.push(n);
      } else visible.push(n);
    }
    // Check credential-named candidates in one batched `git ls-files` call in parallel with statting normal entries.
    const trackedPromise = hidden.length ? this.trackedBatch(full, hidden) : null;
    const statOne = async (n: string): Promise<ProjectedEntry | null> => {
      try {
        const st = await lstat(join(full, n));
        return entryOf(n, st, full);
      } catch {
        return null;
      }
    };
    const out: ProjectedEntry[] = [];
    for (let i = 0; i < visible.length; i += STAT_PARALLEL) {
      for (const e of await Promise.all(visible.slice(i, i + STAT_PARALLEL).map(statOne))) if (e) out.push(e);
    }
    if (trackedPromise) {
      const kept = await trackedPromise;
      if (kept.size) {
        const toStat: string[] = [];
        for (const n of hidden) {
          if (!kept.has(n)) continue;
          this.shown.add(join(full, n));
          toStat.push(n);
        }
        for (let i = 0; i < toStat.length; i += STAT_PARALLEL) {
          for (const e of await Promise.all(toStat.slice(i, i + STAT_PARALLEL).map(statOne))) if (e) out.push(e);
        }
      }
    }
    return out;
  }

  /**
   * The directories that hold what git tracks here, each after the one it is in: what `git status` asks about
   * first, one name at a time and many at once, with no walk to say where it goes next. Brought with the
   * folder's own listing they are one answer; left to be asked for they were a question each (860 of them, and
   * 14 s, in a checkout of 4,000 files). None when this is not a checkout, or git does not say in time.
   */
  private trackedDirs(): Promise<string[]> {
    if (!this.inGitRepo(this.root)) return Promise.resolve([]);
    return new Promise((done) =>
      execFile("git", ["-C", this.root, "ls-files", "-z"], { timeout: TRACKED_MS, maxBuffer: 64 * 1024 * 1024 }, (err, out) => {
        if (err || typeof out !== "string") return done([]);
        const dirs = new Set<string>();
        for (const f of out.split("\0")) {
          for (let at = f.lastIndexOf("/"); at > 0; ) {
            const d = f.slice(0, at);
            if (dirs.has(d)) break;
            dirs.add(d);
            at = d.lastIndexOf("/");
          }
        }
        const depth = new Map<string, number>();
        for (const d of dirs) depth.set(d, d.split("/").length);
        const ok = [...dirs].filter((d) => !d.split("/").some((n) => badPart(n) || projectionHides(n)));
        done(ok.sort((x, y) => depth.get(x)! - depth.get(y)! || (x < y ? -1 : 1)).slice(0, TRACKED_DIRS));
      }),
    );
  }

  /**
   * Directories whose entries a listing answer already carried, each with the names of the
   * directories in it worth looking into: a later answer does not carry it again unasked, and
   * passes through it to the ones below without reading it again.
   */
  private readonly sent = new Map<string, string[]>();
  /** When the machine last asked for directories a listing does not run ahead into. */
  private readonly heavyAsks: number[] = [];

  /** The answer to the question a walk asks next, being put together before it is asked. */
  private ready: { path: string; budget: number; walk: ProjectionWalk | undefined; scan: boolean; ctl: { stop: boolean }; result: Promise<Filled> } | null = null;

  /**
   * `path`'s entries, then as many more directories as `budget` entries allow: what the machine
   * reads next. With no word of how it is walked, the nearest first: the directories below the
   * asked one, then the ones beside it and below those, then beside its parent, a few levels up.
   * In a walk (`walk`, or one that goes into dependency folders one after another), in the walk's
   * own order from the asked directory on, and the answer after this one is started at once, so
   * it is ready when the walk asks. A walk of a tree asks a few times, not once per directory.
   *
   * A directory an earlier answer carried is not sent again unless it is the one asked for or
   * is below it; one that would pass the budget waits to be asked for. Past `fillMs` the answer
   * goes as it is: a slow disk here makes answers smaller, never a read on the machine that fails.
   */
  async list(path: string, budget = PROJECTION_LIST_ENTRIES, forgot: string[] = [], walk?: ProjectionWalk, fillMs = PROJECTION_FILL_MS): Promise<ProjectionListing> {
    // What the machine dropped unopened is not "sent" any more: it comes again with what is near it.
    let forgotAll = false;
    for (const f of forgot.slice(0, PROJECTION_FORGOT_PATHS)) {
      if (f === "") {
        forgotAll = true;
        this.forgetSent();
      } else if (typeof f === "string") this.sent.delete(f);
    }
    const at = this.locate(path);
    const st = lstatSync(at.full, { throwIfNoEntry: false });
    if (!st) throw new ProjectionError("ENOENT");
    if (!st.isDirectory()) throw new ProjectionError("ENOTDIR");
    this.stats.lists++;
    // A walk that goes into such directories one after another is a walk of everything (`find`, `du`,
    // a count of files): for as long as it lasts they come along unasked too. A search that skips
    // them (`rg`, `git status`) never asks for one, and is not sent them.
    // A deep walk that steps directly into a build/dependency dir (`dist`, `node_modules`, ...) is already
    // a full-tree walk: turn `scan` on immediately instead of throwing away `ready` and rescanning siblings 3 times.
    const now = Date.now();
    while (this.heavyAsks.length && now - this.heavyAsks[0]! > SCAN_MS) this.heavyAsks.shift();
    if (walk === "deep" && HEAVY.has(at.name) && at.name !== ".git") {
      while (this.heavyAsks.length < SCAN_ASKS) this.heavyAsks.push(now);
    }
    // Once it is such a walk, any question from inside one of them says it still is (the directories themselves come unasked now).
    if (HEAVY.has(at.name) || (this.heavyAsks.length >= SCAN_ASKS && inHeavy(path))) this.heavyAsks.push(now);
    if (this.heavyAsks.length > SCAN_ASKS * 2) this.heavyAsks.splice(0, this.heavyAsks.length - SCAN_ASKS * 2);
    const scan = this.heavyAsks.length >= SCAN_ASKS;
    const inOrder = walk !== undefined || scan;

    const t0 = performance.now();
    const r = this.ready;
    this.ready = null;
    let out: Filled | undefined;
    // In `inOrder` walks `fill()` does not skip based on `this.sent`, so non-empty `forgot` (from `nodeCap` eviction)
    // does NOT invalidate a matching precomputed `this.ready` answer unless the machine forgot everything (`""`).
    if (r && r.path === path && r.budget === budget && r.walk === walk && r.scan === scan && (inOrder ? !forgotAll : !forgot.length)) {
      // The walk asked what it was expected to: the answer is here, or on its way.
      const timer = setTimeout(() => (r.ctl.stop = true), fillMs);
      try {
        out = await r.result;
        this.stats.ready++;
      } finally {
        clearTimeout(timer);
      }
    } else {
      if (r) {
        // It asked something else: what was put together was never sent.
        r.ctl.stop = true;
        void r.result.then((o) => { for (const k of Object.keys(o.dirs)) this.sent.delete(k); }, () => {}); // prettier-ignore
      }
      // The folder itself is what a machine asks first: one that asks again starts over (it restarted), knowing nothing.
      if (path === "") this.startOver();
      if (this.sent.size > SENT_MAX) this.forgetSent();
      out = await this.fill(path, budget, walk, scan, { stop: false }, fillMs);
    }
    if (out.next !== undefined) {
      const ctl = { stop: false };
      const seed = out.nextEntries ? new Map([[out.next, out.nextEntries]]) : undefined;
      const result = this.fill(out.next, budget, walk, scan, ctl, undefined, seed);
      result.catch(() => {});
      this.ready = { path: out.next, budget, walk, scan, ctl, result };
    }
    this.trace?.(`list ${path || "."} walk=${walk ?? "-"} scan=${scan} forgot=${forgot.length} ${r && r.path === path ? "ready" : r ? `expected ${r.path}` : "cold"} -> ${Object.keys(out.dirs).length} dirs, ${Object.values(out.dirs).reduce((n, e) => n + e.length, 0)} entries, ${Math.round(performance.now() - t0)} ms, next ${out.next ?? "-"}`);
    return out.next !== undefined ? { dirs: out.dirs, next: out.next } : { dirs: out.dirs };
  }

  /** `path`'s entries as they are now, and nothing else (`only`): a directory the machine holds, read again. */
  async listOnly(path: string): Promise<ProjectionListing> {
    const at = this.locate(path);
    const st = lstatSync(at.full, { throwIfNoEntry: false });
    if (!st) throw new ProjectionError("ENOENT");
    if (!st.isDirectory()) throw new ProjectionError("ENOTDIR");
    this.gitRepoCache.clear();
    this.stats.lists++;
    this.stats.dirs++;
    const entries = await this.listAt(path, true);
    this.sent.set(path, entries.filter((e) => e.t === "d").map((e) => e.n));
    return { dirs: { [path]: entries } };
  }

  // ---- what changed here since the machine was told ----

  /** New with each start of this process: a `since` of another one cannot be answered from this one's memory. */
  private readonly epoch = Math.random().toString(36).slice(2, 10);
  private seq = 0;
  /** Directories the machine was sent in which something changed, with the count at their last change. */
  private readonly changed = new Map<string, number>();
  /** The count at which what changed could last not be said (too many, the watch failed, the memory of what was sent started over). */
  private allAt = 0;
  private watcher: FSWatcher | null = null;
  /** The watch could not be kept: every answer says `all`, and the machine reads again what it uses. */
  private blind = false;
  /** Called when something changed that the machine would be told of (`serveProjections` says so to the machine). */
  onChange?: () => void;

  /** The memory of what was sent starts over: which of the machine's directories a change is in can no longer be said. */
  private forgetSent() {
    this.sent.clear();
    this.changed.clear();
    this.allAt = ++this.seq;
  }

  /** The count at which a machine last began with nothing while the watch was on: all it holds was sent after it. */
  private rootAt: number | undefined;

  /**
   * A machine asked for the folder itself: it holds nothing (it never asks that again while it holds anything), so
   * what it is sent from here on is all it has. With the watch on, every change in that is known and nothing has
   * to be read again; saying "anything may have changed" here made the machine ask again for every directory it
   * had just been sent, one question each, before git's first answer. Without the watch it cannot be said.
   */
  private startOver() {
    this.gitRepoCache.clear();
    this.gitCommonCache.clear();
    if (!this.watcher || this.blind) return this.forgetSent();
    this.sent.clear();
    this.changed.clear();
    this.rootAt = this.seq;
  }

  /** A name changed at `rel` (from the folder): its directory is one the machine reads again, if it was sent it. */
  private note(rel: string | null) {
    this.seq++;
    if (rel === null) {
      this.allAt = this.seq;
      return void this.onChange?.();
    }
    const at = rel.split(sep).join("/");
    const dir = at.includes("/") ? at.slice(0, at.lastIndexOf("/")) : "";
    // A directory that came or went shows in the one above it; one that changed inside is named by what changed in it.
    if (!this.sent.has(dir)) return;
    this.changed.set(dir, this.seq);
    if (this.changed.size > CHANGED_MAX) {
      this.changed.clear();
      this.allAt = this.seq;
    }
    this.onChange?.();
  }

  /** Begins the watch (the first `changes` question does too): begun when the folder is first served, nothing the machine is sent changes unseen. */
  watchFolder() {
    if (this.watcher || this.blind) return;
    try {
      this.watcher = watch(this.root, { recursive: true, persistent: false }, (_event, name) => this.note(typeof name === "string" ? name : null));
      this.watcher.on("error", () => {
        this.stopWatching();
        this.blind = true;
      });
    } catch {
      this.blind = true;
    }
    // What changed before the watch began is not known.
    this.allAt = ++this.seq;
  }

  stopWatching() {
    this.watcher?.close();
    this.watcher = null;
  }

  /** The directories the machine was sent that changed since the answer that gave `since`. */
  changes(since: string): ProjectionChanges {
    this.watchFolder();
    const at = `${this.epoch}:${this.seq}`;
    const [epoch, n] = since.split(":");
    // A machine that never asked before holds only what it was sent since it began (`startOver`).
    const first = since === "" && this.rootAt !== undefined && this.rootAt >= this.allAt;
    const from = first ? this.rootAt! : Number(n);
    if (this.blind || (!first && epoch !== this.epoch) || !Number.isSafeInteger(from) || from < this.allAt) return { at, all: true };
    const dirs: string[] = [];
    for (const [dir, seq] of this.changed) {
      // The machine asked with `since`: it has what changed up to there.
      if (seq <= from) this.changed.delete(dir);
      else dirs.push(dir);
    }
    if (dirs.length > PROJECTION_CHANGED_DIRS) return { at, all: true };
    return { at, dirs };
  }

  /** One answer's directories; `next`: the directory a walk in order asks for after them. */
  private async fill(path: string, budget: number, walk: ProjectionWalk | undefined, scan: boolean, ctl: { stop: boolean }, fillMs?: number, seed?: Map<string, ProjectedEntry[]>): Promise<Filled> {
    const dirs: Record<string, ProjectedEntry[]> = {};
    let count = 0;
    let started = performance.now();
    let maxFillMs = fillMs;
    const over = () => count > 0 && (ctl.stop || (maxFillMs !== undefined && performance.now() - started > maxFillMs));
    const full = (rel: string) => (rel ? join(this.root, ...rel.split("/")) : this.root);
    const into = (rel: string) => scan || inHeavy(rel);
    const under = path === "" ? () => true : (rel: string) => rel === path || rel.startsWith(`${path}/`);
    const child = (rel: string, n: string) => (rel ? `${rel}/${n}` : n);
    /**
     * `rel`'s entries: null when the machine has them (an earlier answer carried them), undefined
     * when it cannot be read (it is listed, and fails, when the machine opens it). The machine
     * holds nothing under a directory it asks for (it forgets a directory's entries only after
     * all that is below them), so under the asked one what was sent before is read and sent again.
     */
    // In a walk's order nothing counts as sent: the machine may have forgotten what an earlier walk was
    // sent (it forgets what a walk is done with), and a second walk must not ask for every directory by itself.
    const inOrder = walk !== undefined || scan;
    /** Once what git tracks is in the answer: those are passed through, not read a second time. */
    let seeded = false;
    const read = (rel: string): Promise<ProjectedEntry[] | null | undefined> => {
      const pre = seed?.get(rel);
      if (pre) {
        seed!.delete(rel);
        return Promise.resolve(pre);
      }
      return (seeded && rel in dirs) || (!inOrder && !under(rel) && this.sent.has(rel))
        ? Promise.resolve(null)
        : this.listAt(rel).catch((e) => {
            if (rel === path) throw e;
            return undefined;
          });
    };
    /** Put `rel` in the answer; its directories to look into, or false when it does not fit. */
    const put = (rel: string, entries: ProjectedEntry[] | null | undefined): string[] | false => {
      let kids = entries === null ? this.sent.get(rel) : undefined;
      if (entries) {
        if (rel !== path && count + entries.length > budget) return false;
        dirs[rel] = entries;
        kids = entries.filter((e) => e.t === "d").map((e) => e.n);
        this.sent.set(rel, kids);
        count += entries.length;
        this.stats.dirs++;
      }
      const deep = into(rel);
      return (kids ?? []).filter((n) => deep || !HEAVY.has(n)).map((n) => child(rel, n));
    };
    /** The directories in `up`, as the machine was told them (it holds every directory above one it asks for). */
    const kidsOf = async (up: string): Promise<string[]> => {
      let kids = this.sent.get(up);
      if (!kids) {
        kids = this.gitDirs(up) || this.layersAt(up)
          ? (await this.listAt(up).catch(() => [])).filter((e) => e.t === "d").map((e) => e.n)
          : (await readdir(full(up), { withFileTypes: true }).catch(() => [])).filter((e) => e.isDirectory() && !projectionHides(e.name)).map((e) => e.name);
        this.sent.set(up, kids);
      }
      return kids;
    };

    if (inOrder) {
      // A walk goes depth first, in the order the names were told: the answer goes on from the
      // asked directory the same way, through what comes after it, up to the folder itself. What
      // it brings is what the walk reads next, not the top of every other subtree, and it ends
      // at the first directory that does not fit: that one is what the walk asks for next. A walk
      // that leaves alone what is below a level (`wide`) is brought that level and what is above it.
      const depth = (rel: string) => (rel ? rel.split("/").length : 0);
      const limit = walk === "wide" ? depth(path) : Infinity;
      // The next few directories are read side by side while the one before them is put in.
      const early = new Map<string, Promise<ProjectedEntry[] | null | undefined>>();
      const get = (rel: string) => {
        let p = early.get(rel);
        if (!p) {
          p = read(rel);
          p.catch(() => {});
          early.set(rel, p);
        }
        return p;
      };
      let stack = [path];
      for (let at = path; ; ) {
        while (stack.length) {
          const top = stack[stack.length - 1]!;
          if (over()) return { dirs, next: top };
          for (let i = stack.length - 1; i >= Math.max(0, stack.length - DIR_PARALLEL); i--) get(stack[i]!);
          const entries = await get(top);
          const kids = put(top, entries);
          if (kids === false) return { dirs, next: top, ...(entries ? { nextEntries: entries } : {}) };
          stack.pop();
          early.delete(top);
          if (depth(top) < limit) for (let j = kids.length - 1; j >= 0; j--) stack.push(kids[j]!);
          if (count >= budget && stack.length) return { dirs, next: stack[stack.length - 1]! };
        }
        if (at === "") return { dirs };
        const up = at.includes("/") ? at.slice(0, at.lastIndexOf("/")) : "";
        const kids = await kidsOf(up);
        const deep = into(up);
        const after = kids.slice(kids.indexOf(at.slice(up ? up.length + 1 : 0)) + 1).filter((n) => deep || !HEAVY.has(n));
        stack = after.map((n) => child(up, n)).reverse();
        at = up;
      }
    }

    /** Breadth-first from `queue`, a few directories side by side; false once the budget or the time is spent. */
    const sweep = async (queue: string[]): Promise<boolean> => {
      for (let i = 0; i < queue.length; ) {
        if (over()) return false;
        const batch = queue.slice(i, i + (queue[i] === path ? 1 : DIR_PARALLEL));
        i += batch.length;
        const listed = await Promise.all(batch.map(read));
        for (let k = 0; k < batch.length; k++) {
          const kids = put(batch[k]!, listed[k]);
          if (kids === false) continue; // a smaller one further on may still fit
          for (const n of kids) queue.push(n);
          if (count >= budget) return false;
        }
      }
      return true;
    };
    if (path === "") {
      // The folder itself is asked for once, first: with it comes every directory git tracks something in.
      const tracked = await this.trackedDirs();
      // Reset the fill clock after `trackedDirs()` so spawning `git` does not starve the root listing of fill time.
      started = performance.now();
      if (tracked.length) {
        put(path, await read(path));
        for (let i = 0; i < tracked.length && count < budget && !over(); i += DIR_PARALLEL) {
          const batch = tracked.slice(i, i + DIR_PARALLEL);
          const listed = await Promise.all(batch.map(read));
          for (let k = 0; k < batch.length; k++) if (listed[k]) put(batch[k]!, listed[k]);
        }
        this.stats.tracked += Object.keys(dirs).length - 1;
        seeded = true;
      } else if (fillMs === PROJECTION_FILL_MS) {
        // Non-git parent folder (e.g. a directory holding dozens of worktrees): cap initial fill so startup stays snappy.
        maxFillMs = PROJECTION_ROOT_FILL_MS;
      }
    }
    if (!(await sweep([path]))) return { dirs };
    // Room left: what is beside the asked directory, then beside its parent, a few levels up. Not up to
    // the folder itself: what is beside a whole checkout is another checkout, which nobody asked about.
    let up = path;
    for (let level = 0; level < CLIMB && up.includes("/"); level++) {
      up = up.slice(0, up.lastIndexOf("/"));
      const deep = into(up);
      const base = up;
      if (!(await sweep((await kidsOf(up)).filter((n) => deep || !HEAVY.has(n)).map((n) => child(base, n))))) break;
    }
    return { dirs };
  }

  /** Up to `len` bytes of the file at `off` (short at its end). */
  read(path: string, off: number, len: number): Uint8Array {
    if (!Number.isSafeInteger(off) || off < 0 || !Number.isSafeInteger(len) || len < 0) throw new ProjectionError("EIO");
    const at = this.locate(path);
    if (!at.name) throw new ProjectionError("EISDIR");
    if (inGitTemp(path)) throw new ProjectionError("ENOENT");
    const shown = isGitConfig(path) ? this.shownConfig(path) : null;
    if (shown) {
      const part = shown.subarray(Math.min(off, shown.length), Math.min(shown.length, off + Math.min(len, PROJECTION_READ_BYTES)));
      this.stats.reads++;
      this.stats.bytes += part.length;
      return new Uint8Array(part);
    }
    let fd: number;
    try {
      fd = openSync(at.full, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    } catch (e) {
      const code = (e as NodeJS.ErrnoException).code;
      throw new ProjectionError(code === "ENOENT" || code === "ELOOP" || code === "EMLINK" ? "ENOENT" : code === "EACCES" || code === "EPERM" ? "EACCES" : "EIO");
    }
    try {
      const st = fstatSync(fd);
      if (st.isDirectory()) throw new ProjectionError("EISDIR");
      if (!st.isFile()) throw new ProjectionError("ENOENT");
      const want = Math.min(len, PROJECTION_READ_BYTES, Math.max(0, st.size - off));
      const buf = new Uint8Array(want);
      let got = 0;
      while (got < want) {
        const n = readSync(fd, buf, got, want - got, off + got);
        if (n <= 0) break;
        got += n;
      }
      this.stats.reads++;
      this.stats.bytes += got;
      this.trace?.(`read ${path} off=${off} len=${got}`);
      return got === want ? buf : buf.subarray(0, got);
    } finally {
      closeSync(fd);
    }
  }

  /**
   * Many small files at once (`ProjectionFetch` `bulk`): each by the same rules as `read`, so nothing comes this
   * way that a read would refuse. A file that cannot be read is left out, and so is everything past the answer's size.
   */
  bulk(paths: string[]): ProjectionBulk {
    const files: Record<string, string> = {};
    let total = 0;
    let read = 0;
    for (const path of paths.slice(0, PROJECTION_BULK_FILES)) {
      if (typeof path !== "string" || !path) continue;
      const before = { reads: this.stats.reads, bytes: this.stats.bytes };
      const trace = this.trace;
      this.trace = undefined; // one line for the question, not one per file
      try {
        const bytes = this.read(path, 0, PROJECTION_BULK_FILE_BYTES);
        if (total + bytes.length > PROJECTION_READ_BYTES) {
          Object.assign(this.stats, before);
          break;
        }
        total += bytes.length;
        read++;
        files[path] = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString("base64");
      } catch {
        // Gone, hidden, or not a file: the machine asks for it by itself if something reads it.
      } finally {
        this.trace = trace;
      }
    }
    this.stats.bulks++;
    this.trace?.(`bulk ${paths.length} asked -> ${read} files, ${total} bytes (first ${paths[0] ?? "-"})`);
    return { files };
  }

  /** Non-blocking version of `bulk` used by `answer()` so large eager batches yield to incoming `list`/`changes` RPCs. */
  async bulkAsync(paths: string[]): Promise<ProjectionBulk> {
    const files: Record<string, string> = {};
    let total = 0;
    let read = 0;
    let sinceYield = 0;
    const list = paths.slice(0, PROJECTION_BULK_FILES);
    for (const path of list) {
      if (typeof path !== "string" || !path) continue;
      if (++sinceYield >= 32) {
        sinceYield = 0;
        await new Promise<void>((r) => setImmediate(r));
      }
      const before = { reads: this.stats.reads, bytes: this.stats.bytes };
      const trace = this.trace;
      this.trace = undefined;
      try {
        const bytes = this.read(path, 0, PROJECTION_BULK_FILE_BYTES);
        if (total + bytes.length > PROJECTION_READ_BYTES) {
          Object.assign(this.stats, before);
          break;
        }
        total += bytes.length;
        read++;
        files[path] = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString("base64");
      } catch {
        // Gone, hidden, or not a file: the machine asks for it by itself if something reads it.
      } finally {
        this.trace = trace;
      }
    }
    this.stats.bulks++;
    this.trace?.(`bulk ${paths.length} asked -> ${read} files, ${total} bytes (first ${paths[0] ?? "-"})`);
    return { files };
  }

  async answer(ask: ProjectionFetch): Promise<{ json: ProjectionListing | ProjectionBulk | ProjectionChanges } | { bytes: Uint8Array }> {
    if (ask.op === "changes") return { json: this.changes(typeof ask.since === "string" ? ask.since : "") };
    if (ask.op === "list" && ask.only === true) return { json: await this.listOnly(ask.path) };
    if (ask.op === "list") return { json: await this.list(ask.path, undefined, Array.isArray(ask.forgot) ? ask.forgot : [], ask.walk) };
    if (ask.op === "read") return { bytes: this.read(ask.path, ask.off, ask.len) };
    if (ask.op === "bulk" && Array.isArray(ask.paths)) return { json: await this.bulkAsync(ask.paths) };
    throw new ProjectionError("EIO");
  }
}

export type ProjectionServer = {
  /** Serve `cwd` as the projected folder `id` from now on. */
  add(id: string, cwd: string): ProjectionSource;
  /** Say again which folders are served here: the control plane only hears it for a folder whose start it knows of. */
  announce(): void;
  has(id: string): boolean;
  ids(): string[];
  stop(): void;
};

/**
 * Answer the machines' questions about this computer's projected folders until `stop()`. One
 * live socket carries the questions; each answer goes back as one HTTP request.
 */
export function serveProjections(client: CloudClient, o: { log?: (line: string) => void; refreshMs?: number; trace?: boolean; tellMs?: number } = {}): ProjectionServer {
  const sources = new Map<string, ProjectionSource>();
  let socket: LiveSocket | null = null;
  let timer: ReturnType<typeof setInterval> | null = null;
  const said = new Map<string, string>();
  /** Folders with a change the machine was not told of yet, said together a moment later: a save is several events. */
  const dirty = new Set<string>();
  let telling: ReturnType<typeof setTimeout> | null = null;
  const tell = (id: string) => {
    dirty.add(id);
    telling ??= setTimeout(() => {
      telling = null;
      const ids = [...dirty].filter((x) => sources.has(x));
      dirty.clear();
      if (socket && ids.length) socket.send({ op: "ext", ns: FOLDER_NS, type: "changed", body: { ids } satisfies ProjectionChanged });
    }, o.tellMs ?? 200);
  };
  const register = () => {
    if (socket && sources.size) socket.send({ op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [...sources.keys()] } });
    // What each folder was asked for since the last line, for the log.
    for (const [id, src] of sources) {
      const line = `${src.stats.lists} listings (${src.stats.dirs} directories, ${src.stats.ready} ready before asked), ${src.stats.reads} reads (${src.stats.bytes} bytes, ${src.stats.bulks} questions for many), ${src.stats.refused} refused`;
      if (said.get(id) !== line && src.stats.lists + src.stats.reads > 0) o.log?.(`projection ${src.name} ${id}: ${line}`);
      said.set(id, line);
    }
  };

  async function serve(ask: ProjectionAsk) {
    const src = sources.get(ask.id);
    const url = `/v1/folders/${encodeURIComponent(ask.id)}/answers/${encodeURIComponent(ask.req)}`;
    try {
      if (!src) throw new ProjectionError("EIO", "this computer does not serve that folder");
      const a = await src.answer(ask);
      // A listing is mostly names: it goes packed (a tenth of its size), and the machine's fetch unpacks it.
      if ("json" in a) await client.raw("POST", `${url}?enc=gzip`, Bun.gzipSync(Buffer.from(JSON.stringify(a.json))));
      else {
        // Text packs to a fraction; what is packed already (a git pack, an image) is found out on its first piece and sent as it is.
        const raw = a.bytes as Uint8Array<ArrayBuffer>;
        const packed = raw.length > 4096 && Bun.gzipSync(raw.subarray(0, 4096), { level: 1 }).length < 3000 ? Bun.gzipSync(raw, { level: 1 }) : null;
        if (packed && packed.length < raw.length * 0.8) await client.raw("POST", `${url}?enc=gzip`, packed);
        else await client.raw("POST", url, a.bytes);
      }
    } catch (e) {
      const code: ProjectionErrorCode = e instanceof ProjectionError ? e.code : "EIO";
      if (!(e instanceof ProjectionError)) o.log?.(`projection ${ask.id}: ${ask.op} failed: ${(e as Error).message}`);
      await client.call("POST", `${url}?error=${code}`, {}).catch(() => {});
    }
  }

  const start = () => {
    if (socket) return;
    socket = client.live((m: FromControl) => {
      if (m.op === "ext" && m.ns === FOLDER_NS && m.type === "fetch") void serve(m.body as ProjectionAsk);
    });
    // A socket that reconnected is a new one to the control plane: saying it again covers that.
    timer = setInterval(register, o.refreshMs ?? 5000);
    (timer as { unref?: () => void }).unref?.();
  };

  return {
    add(id, cwd) {
      const src = new ProjectionSource(cwd);
      if (o.trace) src.trace = (line) => o.log?.(`projection ${src.name}: ${line}`);
      src.onChange = () => tell(id);
      src.watchFolder();
      sources.set(id, src);
      start();
      register();
      // A folder served again by a new process (the app was opened again, `cloud serve` began) may have changed while
      // nobody answered for it, and its machine had stopped asking (it asks a computer that is away seldom): it is
      // told once, and asks now. For a folder whose chat has not started yet nobody is told.
      tell(id);
      return src;
    },
    announce: register,
    has: (id) => sources.has(id),
    ids: () => [...sources.keys()],
    stop() {
      if (timer) clearInterval(timer);
      if (telling) clearTimeout(telling);
      telling = null;
      socket?.close();
      socket = null;
      for (const src of sources.values()) src.stopWatching();
      sources.clear();
    },
  };
}
