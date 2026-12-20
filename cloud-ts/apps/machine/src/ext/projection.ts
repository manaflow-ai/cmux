import { spawn } from "node:child_process";
import { closeSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, readSync, statSync, writeFileSync, writeSync, rmSync } from "node:fs";
import { totalmem, userInfo } from "node:os";
import { join } from "node:path";
import type {
  FolderProjection,
  FolderTransport,
  MachineFolderProjectRequest,
  MachineFolderRestoreResponse,
  ProjectedEntry,
  ProjectionFetch,
  ProjectionListing,
  ProjectionWalk,
  ProjectionBulk,
  ProjectionChanges,
} from "@cloud-ts/protocol/ext/folder";
import {
  FOLDER_MAX_BYTES,
  FOLDER_MAX_FILES,
  PROJECTION_FETCH_MS,
  PROJECTION_FORGOT_PATHS,
  PROJECTION_READ_BYTES,
  PROJECTION_BULK_FILE_BYTES,
  PROJECTION_BULK_FILES,
} from "@cloud-ts/protocol/ext/folder";
import { watchResume } from "../boot.ts";
import { controlHttpBase, controlIdentity } from "../identity.ts";
import { ERRNO, P9Error, type P9Node, type P9Tree, serveP9 } from "./projection-9p.ts";
import { serveNfs4 } from "./projection-nfs4.ts";
import { startHydration } from "./projection-hydrate.ts";
import { chatFolderPath } from "./home-path.ts";
import type { MachineApi } from "./types.ts";

// The machine's half of a projected folder (protocol/src/ext/folder.ts): a folder of the
// person's computer too big to copy, shown here as it is there.
//
//   ~/chats/folders/<session>/<name>           the chat's cwd: a kernel overlay of
//     lower  ~/.cloud-ts/projection/<id>/lower   the folder, read-only: a 9p or NFSv4 mount of the server below
//     upper  ~/.cloud-ts/projection/<id>/upper   everything the agent writes (never sent anywhere)
//
// Which of the two mounts is the kernel's to say (`projectionTransport`): NFSv4 where it has it (the
// standard machine image has nothing else: no 9p, no FUSE, no modules to load), else 9p; where it has
// neither, the start is refused in words. The file server (projection-9p.ts, projection-nfs4.ts)
// answers from `ProjectedTree`: a directory is asked of the
// person's computer the first time it is opened (the answer brings the directories below it
// too, so a walk costs a few questions), a file's bytes the first time they are read, in
// blocks kept in a sparse file on this machine's disk. The kernel keeps names, stats and pages
// it has seen, so most calls never reach this process a second time. While the
// computer is away, what was fetched still reads and the rest fails with EIO after
// `PROJECTION_FETCH_MS`, never a hang.
//
// The folder stays the person's: what they change on their computer after the start shows here. The
// computer says when something changed (Ext `changed`), and the tree asks what (`changes`); it also asks by
// itself while the kernel is asking (at most every `FRESH_MS`), after a pause, and now and then. A
// directory named in the answer is marked, its count of changes goes up, and it is read again the next
// time anything in it is asked about. Over NFS the kernel asks about a directory again every second
// (`acdirmin`), sees the count moved, and looks its names up again: a new file, an edit, a rename and a
// delete show within a few seconds. Two things the kernel keeps that no file server can reach are let go
// of by hand (`release`): the overlay remembers for good that a name was not there, and 9p's client
// (`cache=loose`) never asks about anything twice.

/**
 * The biggest message the kernel and the file server exchange. The kernel sets aside one unbroken piece of
 * memory this big for every call: at 1 MiB, a machine whose memory was full of the names of a big walk had
 * none left in one piece, and reading a directory failed with "Cannot allocate memory".
 */
const P9_MSIZE = 128 * 1024;

/** The kernel's memory for names it can give back, in bytes (0 where it cannot be read). */
function reclaimableNames(): number {
  try {
    const m = /^SReclaimable:\s+(\d+) kB/m.exec(readFileSync("/proc/meminfo", "utf8"));
    return m ? Number(m[1]) * 1024 : 0;
  } catch {
    return 0;
  }
}

/** Bytes of a file fetched and kept as one piece. */
const BLOCK = 256 * 1024;
/** Blocks in one question at most (`PROJECTION_READ_BYTES`). */
const RUN = Math.floor(PROJECTION_READ_BYTES / BLOCK);
/** Questions to the person's computer in flight at once. */
const PARALLEL = 12;
/** Listings kept for a parent that has not arrived; past this they are dropped and asked for again when opened. */
const EARLY_MAX = 20_000;
/** Read-ahead of a directory's other files: none bigger than this, and no more than this in all per directory. */
const AHEAD_FILE_BYTES = 256 * 1024;
const AHEAD_DIR_BYTES = 8 * 1024 * 1024;
/** The person's computer is asked what changed at most this often, and only while the folder is being used. */
export const FRESH_MS = 1000;
/**
 * A call waits for that answer only when the last one is older than this (the folder was not in use for a while: what
 * the person changed meanwhile must show in the very next answer). While the folder is in steady use the question is
 * asked beside the calls, which never wait: a walk or a build is not slowed by it.
 */
const FRESH_BLOCK_MS = 3000;
/** A call waits this long at most for that answer; a slow one is applied when it comes. */
const FRESH_WAIT_MS = 1500;
/** After the computer did not answer, it is not asked again for this long (it is away), and no call waits for it. */
const AWAY_MS = 10_000;
/** A control plane or a computer that does not know the question is asked this seldom. */
const UNKNOWN_MS = 5 * 60_000;
/**
 * How long after a change is known the kernel is made to let go of what it holds: past the second its NFS client
 * keeps a directory's attributes (`acdirmax=1`), so a name asked for again is asked of the file server.
 */
const RELEASE_MS = 1200;
/** Without a word from the computer it is asked anyway: this often while the folder is in use, this seldom while it is not. */
const BACKGROUND_MS = 10_000;
const IDLE_MS = 60_000;
/** A directory that could not be read again is tried again after this long; until then it reads as it was. */
const STALE_RETRY_MS = 5000;

/**
 * Files fetched before anything reads them, the moment a listing names them: what git and an agent read, one
 * after another, the first time they look at a folder. A repository with thousands of branches keeps a file
 * of 41 bytes for each; read one at a time through the person's computer they held a chat's first answer back
 * for most of a minute. They come many to a question (`bulk`).
 */
// `.git` as a file: the pointer of a submodule or a linked worktree, which git reads for every one of them in a status.
const EAGER_NAMES = new Set([".git", "CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", "AGENTS.override.md", "GEMINI.md", "SKILL.md", ".gitignore", ".gitattributes", ".gitmodules", ".ignore", ".rgignore", ".mcp.json"]);
/** An agent's own directories in a folder: its settings, commands, rules and skills. */
const EAGER_DIRS = new Set([".claude", ".codex", ".agents", ".cursor"]);
/** In a git directory: only git's own small metadata subdirs are fetched ahead (never objects/logs/hooks or arbitrary trees parked inside `.git`). */
const GIT_EAGER_DIRS = new Set(["refs", "info", "worktrees", "modules", "branches"]);
const GIT_NOT_EAGER = new Set(["objects", "logs", "lfs", "hooks", "rr-cache", "svn"]);
/** Where no file is fetched ahead: dependency and build output, read only by what asks for it. */
const EAGER_SKIP = new Set(["node_modules", "target", "dist", "build", "out", ".next", ".turbo", ".cache", "DerivedData", "Pods", ".build", ".venv", "venv", "__pycache__", ".gradle"]);
const EAGER_GIT_FILE_BYTES = 64 * 1024;
/** No more than this is fetched ahead for one folder, whatever it holds. */
const EAGER_MAX_FILES = 40_000;
const EAGER_MAX_BYTES = 96 * 1024 * 1024;
/** One `bulk` question: this many files and about this many bytes at most (the answer is capped at `PROJECTION_READ_BYTES`). */
const BULK_FILES = Math.min(1500, PROJECTION_BULK_FILES);
const BULK_BYTES = Math.floor(PROJECTION_READ_BYTES * 0.7);
/** `bulk` questions for files nothing asked for yet, in flight at once: the rest of the slots stay for what is being read. */
const EAGER_PARALLEL = 3;

/** Whether a file at `dir` (its parts from the folder) named `name` is one to fetch before it is read. */
export function eagerFile(dir: readonly string[], name: string, size: number): boolean {
  if (size <= 0 || size > PROJECTION_BULK_FILE_BYTES) return false;
  const git = dir.indexOf(".git");
  if (git >= 0) {
    if (git + 1 < dir.length) {
      if (!GIT_EAGER_DIRS.has(dir[git + 1]!)) return false;
      for (let i = git + 1; i < dir.length; i++) if (GIT_NOT_EAGER.has(dir[i]!)) return false;
    }
    return size <= EAGER_GIT_FILE_BYTES;
  }
  for (const d of dir) if (EAGER_SKIP.has(d)) return false;
  if (EAGER_NAMES.has(name)) return true;
  for (const d of dir) if (EAGER_DIRS.has(d)) return true;
  return false;
}

/**
 * Entries of the folder held in memory at most (`CLOUD_TS_PROJECTION_NODES`; otherwise by the machine's
 * memory, about a twelfth of it), plus what the newest answer brought. A walk of a folder of millions of files (`find`, `du`) passes
 * every one of them through here: past this, the directories read longest ago are forgotten,
 * deepest first, and asked of the computer again if something comes back to them.
 */
export const nodeCap = (env: Record<string, string | undefined> = process.env, mem = totalmem()) =>
  Math.max(1000, Number(env.CLOUD_TS_PROJECTION_NODES) || Math.min(4_000_000, Math.max(200_000, Math.floor(mem / 12 / 400))));

/** `blocks`: the pieces of the file this machine holds (in the cache file named by its ino). */
/**
 * `marks`: how often the computer said something changed in the directory; `seen`: the count its entries were last read at
 * (they are old while the two differ). `gen`: counts a file's versions (bytes fetched of an older one are dropped).
 */
type Node = P9Node & { parent: Node | null; whole?: number; marks?: number; seen?: number; markGen?: number; staleTried?: number; gen?: number; kids?: Map<string, Node>; lower?: Map<string, Node>; blocks?: Set<number>; readHere?: number; swept?: boolean; next?: number; ahead?: number; listedKids?: number; opened?: boolean; dirs?: boolean; batch?: number; known?: boolean; keptDirs?: Map<string, Node> };
export type Fetcher = (ask: ProjectionFetch) => Promise<Response>;

/**
 * An answer the computer packed (gzip) comes unpacked by `fetch`. Behind the hosted control plane it came
 * packed still: the edge packs once more a body that says it is gzip, and `fetch` undoes only that. So what
 * is still gzip is unpacked here; an answer that came right is left as it is.
 */
export function unpacked(d: Uint8Array): Uint8Array {
  for (let i = 0; i < 2 && d.length > 18 && d[0] === 0x1f && d[1] === 0x8b && d[2] === 8; i++) {
    try {
      d = Bun.gunzipSync(d as Uint8Array<ArrayBuffer>);
    } catch {
      break; // bytes that only begin like gzip
    }
  }
  return d;
}

const errnoOf = (code: unknown) => (typeof code === "string" && code in ERRNO ? ERRNO[code as keyof typeof ERRNO] : ERRNO.EIO);

/**
 * A file git looks things up in by jumping about (a pack's index, the commit graph, the index of many packs): the
 * first `git status` and `git log` in a big repository read forty pages of them, one after another.
 */
export function gitMap(path: string): boolean {
  return /(^|\/)\.git\/(.+\/)?objects\/(pack\/(pack-[^/]+\.idx|multi-pack-index)|info\/(commit-graph|commit-graphs\/[^/]+\.graph))$/.test(path);
}
/** The biggest such file brought whole, and the most of them in all (past it they are read by the page, as before). */
const WHOLE_BYTES = 64 * 1024 * 1024;
const WHOLE_MAX_BYTES = 256 * 1024 * 1024;

export class ProjectedTree implements P9Tree {
  readonly root: Node;
  private nextIno = 2;
  private wholeBytes = 0;
  private listing = new Map<Node, Promise<Map<string, Node>>>();
  private fetching = new Map<string, Promise<void>>();
  private running = 0;
  private waiters: (() => void)[] = [];
  private lowWaiters: (() => void)[] = [];
  readonly stats = { lists: 0, listMs: 0, reads: 0, bytes: 0, failed: 0, ahead: 0, nodes: 0, forgotten: 0, bulks: 0, bulkFiles: 0, eager: 0, polls: 0, changed: 0, relists: 0, whole: 0 };
  /** Why the last question that failed did, in the control plane's words (for a start that fails, and the log). */
  lastFailure = "";
  /** Directories whose entries are held, the one used longest ago first. */
  private readonly held = new Map<Node, true>();
  private readonly folds: boolean;

  constructor(
    p: FolderProjection,
    private readonly fetcher: Fetcher,
    /** Where fetched bytes are kept. */
    private readonly cacheDir: string,
    readonly cap = nodeCap(),
  ) {
    this.root = this.node(p.root, null);
    this.folds = p.fold === true;
    mkdirSync(cacheDir, { recursive: true });
  }

  private node(e: ProjectedEntry, parent: Node | null): Node {
    const ms = Number(e.mt) || 0;
    return {
      ino: parent ? this.nextIno++ : 1,
      t: e.t === "d" || e.t === "l" ? e.t : "f",
      mode: Number(e.m) & 0o7777,
      size: Math.max(0, Number(e.s) || 0),
      mtime: Math.floor(ms / 1000),
      mtimeNs: Math.floor(ms % 1000) * 1e6,
      ...(e.t === "l" ? { link: String(e.l ?? "") } : {}),
      name: e.n,
      parent,
    };
  }

  private pathOf(n: Node): string {
    const parts: string[] = [];
    for (let at: Node | null = n; at?.parent; at = at.parent) parts.push(at.name);
    return parts.reverse().join("/");
  }

  /** One question at a time per slot; demand calls jump ahead of background eager `bulk` calls. */
  private async ask(a: ProjectionFetch, lowPriority = false): Promise<Response> {
    while (this.running >= PARALLEL) await new Promise<void>((r) => (lowPriority ? this.lowWaiters : this.waiters).push(r));
    this.running++;
    try {
      let r: Response;
      try {
        r = await this.fetcher(a);
      } catch (e) {
        this.lastFailure = `no answer from the control plane (${(e as Error).message})`;
        throw new P9Error(ERRNO.EIO); // the link is down, or the answer never came
      }
      if (!r.ok) {
        const j = (await r.json().catch(() => null)) as { code?: string; error?: string } | null;
        this.lastFailure = `${r.status}${j?.error ? `: ${j.error}` : ""}`;
        throw new P9Error(errnoOf(j?.code));
      }
      return r;
    } catch (e) {
      this.stats.failed++;
      throw e;
    } finally {
      this.running--;
      (this.waiters.shift() ?? this.lowWaiters.shift())?.();
    }
  }

  private adopt(dir: Node, entries: ProjectedEntry[]): Map<string, Node> {
    const kids = new Map<string, Node>();
    const kept = dir.keptDirs;
    dir.keptDirs = undefined;
    for (const e of entries) {
      if (!e || typeof e.n !== "string" || !e.n || e.n === "." || e.n === ".." || e.n.includes("/") || e.n.includes("\0")) continue;
      // A directory the kernel knows from before this one was forgotten is the same one again: the kernel
      // goes on asking by the old one, and must find under it what an answer brings for its path.
      const old = e.t === "d" ? kept?.get(e.n) : undefined;
      if (old) {
        const ms = Number(e.mt) || 0;
        old.mode = Number(e.m) & 0o7777;
        old.mtime = Math.floor(ms / 1000);
        old.mtimeNs = Math.floor(ms % 1000) * 1e6;
        kids.set(e.n, old);
      } else kids.set(e.n, this.node(e, dir));
    }
    dir.kids = kids;
    dir.lower = undefined;
    this.eager(dir, kids);
    dir.seen = dir.marks;
    this.clearStale(dir);
    dir.staleTried = undefined;
    this.stats.nodes += kids.size;
    dir.batch = this.batch;
    this.held.set(dir, true);
    if (dir.parent) dir.parent.listedKids = (dir.parent.listedKids ?? 0) + 1;
    // Listings that came before this one, for directories in it: they have their place now.
    if (this.early.size) {
      const base = this.pathOf(dir);
      for (const [n, k] of kids) {
        if (k.t !== "d" || !this.early.size) continue;
        const rel = base ? `${base}/${n}` : n;
        const held = this.early.get(rel);
        if (!held) continue;
        this.early.delete(rel);
        if (!k.kids && !this.listing.has(k)) this.adopt(k, held);
      }
    }
    return kids;
  }

  /**
   * Past the cap: forget directories' entries until a fifth of the cap is free. Only a directory with nothing held below it goes (so nothing held is ever out of reach
   * of the folder's top), which empties a subtree from its leaves up over a few passes. What
   * the kernel still holds of a forgotten directory keeps working: its files read from the
   * blocks kept on disk, and opening it asks the computer again.
   */
  private forget(keep: Node) {
    if (this.stats.nodes <= Math.max(this.cap, this.full)) return;
    const target = this.cap * 0.8;
    // Listings waiting for a parent that has not come are not counted: at the cap they go first.
    if (this.early.size > 500) this.early.clear();
    const drop = (d: Node) => {
      for (const k of d.kids!.values()) if (k.t === "d" && k.known) (d.keptDirs ??= new Map()).set(k.name, k);
      this.stats.nodes -= d.kids!.size;
      this.stats.forgotten++;
      d.kids = undefined;
      d.lower = undefined;
      d.dirs = undefined;
      d.swept = false;
      d.readHere = 0;
      d.seen = d.marks;
      this.clearStale(d);
      // Never opened: the computer thinks it is here. The next question says it is not.
      if (!d.opened) this.forgotAhead.push(this.pathOf(d));
      d.opened = false;
      this.held.delete(d);
      if (d.parent?.listedKids) d.parent.listedKids--;
    };
    // Where a walk is now, and every directory above that: the kernel is still reading names out of them
    // (it lists a directory, then goes into its directories one by one), though all below them may be gone.
    const inUse = new Set<Node>();
    for (const from of [keep, this.lastOpened]) for (let at: Node | null = from; at && !inUse.has(at); at = at.parent) inUse.add(at);
    const free = (d: Node) => !inUse.has(d) && d !== this.root && !d.listedKids && !this.listing.has(d) && d.kids !== undefined;
    // First what was opened, longest ago first: a walk is done with it. A directory goes only after
    // the ones in it, so another look takes what the last one freed.
    for (let pass = 0; pass < 8 && this.stats.nodes > target; pass++) {
      const before = this.stats.nodes;
      for (const d of this.held.keys()) {
        if (this.stats.nodes <= target) break;
        if (d.opened && free(d)) drop(d);
      }
      if (this.stats.nodes === before) break;
    }
    // Then what came unasked and was never opened, the longest held first: the top of some other part of
    // the folder, or what came ahead of another walk. Never what the newest answer brought, nor the batch the
    // walk is currently stepping through (when a 1-chunk prefetch already bumped `this.batch`).
    if (this.stats.nodes > target) {
      for (const d of this.held.keys()) {
        if (this.stats.nodes <= target) break;
        if (d.batch !== this.batch && d.batch !== this.walkBatch && free(d)) drop(d);
      }
    }
    this.full = this.stats.nodes > this.cap ? this.stats.nodes + Math.ceil(this.cap / 20) : 0;
  }

  private lastOpened: Node | null = null;
  private lastOpenedAt = Number.NEGATIVE_INFINITY;
  private activeReads = 0;
  private lastReadAt = Number.NEGATIVE_INFINITY;
  /** Above zero: directories are opened and then the ones in them. Below: the ones in them are left alone. */
  private depthLean = 0;
  /** The batch the walk is currently stepping through (protected from eviction while a 1-chunk prefetch lands). */
  private walkBatch = 0;
  /** The next directory the computer expects this walk to reach, prefetched once the walk steps into `prefetchBatch`. */
  private prefetchNext: string | undefined;
  private prefetchBatch = 0;

  known(node: P9Node) {
    (node as Node).known = true;
  }

  /** The file server's word that `dir` is being read from its start: how the folder is being walked shows in the order. */
  opened(dir: P9Node) {
    const d = dir as Node;
    const now = performance.now();
    // After a pause in directory opens, let a new command establish its own walk shape instead of inheriting an old `find`.
    if (Number.isFinite(this.lastOpenedAt) && now - this.lastOpenedAt > 2000) this.depthLean = 0;
    this.lastOpenedAt = now;
    if (d.batch) this.walkBatch = d.batch;
    // Once a deep walk actually steps into the batch whose answer named `prefetchNext`, start fetching that next
    // chunk in the background so network RTT overlaps the walk (strictly at most 1 chunk ahead; stops if `head` exits).
    if (this.prefetchNext && d.batch === this.prefetchBatch) {
      const nextPath = this.prefetchNext;
      this.prefetchNext = undefined;
      this.prefetch(nextPath);
    }
    const last = this.lastOpened;
    if (last === d) return;
    this.lastOpened = d;
    // The directories above the one being read are in use too: with several walks at once (a search's
    // threads), each keeps its own way down from being forgotten.
    for (let at: Node | null = d; at; at = at.parent) this.touch(at);
    if (!last) return;
    if (d.parent === last) this.depthLean = Math.min(6, this.depthLean + 1);
    else if (last.kids && this.hasDirs(last) && !this.below(d, last)) this.depthLean = Math.max(-6, this.depthLean - 1);
  }

  /** Background 1-chunk lookahead for the next directory in a deep walk (cold or stale after `{ all: true }`). */
  private prefetch(rel: string) {
    if (this.running >= PARALLEL - 2) return;
    let at: Node | undefined = this.root;
    for (const name of rel.split("/")) at = at?.kids?.get(name);
    if (at && at.t === "d" && ((!at.kids && !this.listing.has(at)) || (at.kids && this.old(at) && !this.relisting.has(at)))) void this.children(at).catch(() => {});
  }

  private hasDirs(d: Node): boolean {
    if (d.dirs === undefined) {
      d.dirs = false;
      for (const k of d.kids!.values()) if (k.t === "d") { d.dirs = true; break; } // prettier-ignore
    }
    return d.dirs;
  }

  private below(d: Node, top: Node): boolean {
    for (let at: Node | null = d.parent; at; at = at.parent) if (at === top) return true;
    return false;
  }

  /** How the folder is being walked, once the order of opens says so. */
  walk(): ProjectionWalk | undefined {
    return this.depthLean >= 2 ? "deep" : this.depthLean <= -2 ? "wide" : undefined;
  }

  /** Directories dropped before they were opened, to tell the computer with the next question. */
  private forgotAhead: string[] = [];

  /** Counts the answers taken in: a directory knows which one brought it. */
  private batch = 0;

  /** Nothing could be forgotten at this many entries (all of it is above something held): not tried again until there are more. */
  private full = 0;

  /** `dir` was just used: it is the last to be forgotten. */
  private touch(dir: Node) {
    dir.opened = true;
    if (this.held.delete(dir)) this.held.set(dir, true);
  }

  /**
   * Listings of directories whose parent is not known here yet. Questions are asked several at
   * a time, and the computer does not send a directory twice: an answer can carry a directory
   * whose parent is in another answer still on its way. It is kept until that one lands.
   */
  private readonly early = new Map<string, ProjectedEntry[]>();

  /** A name spelled in another case, when the computer's disk would find it (`FolderProjection.fold`). */
  fold(dir: P9Node, name: string): P9Node | undefined {
    if (!this.folds) return undefined;
    const d = dir as Node;
    if (!d.kids) return undefined;
    if (!d.lower) {
      d.lower = new Map();
      for (const [n, k] of d.kids) if (!d.lower.has(n.toLowerCase())) d.lower.set(n.toLowerCase(), k);
    }
    return d.lower.get(name.toLowerCase());
  }

  children(dir: P9Node): Promise<Map<string, P9Node>> {
    const d = dir as Node;
    if (d.kids) {
      this.touch(d);
      if (this.old(d)) return this.relist(d);
      return Promise.resolve(d.kids);
    }
    let p = this.listing.get(d);
    if (!p) {
      const path = this.pathOf(d);
      p = (async () => {
        this.stats.lists++;
        const dropped = this.forgotAhead;
        this.forgotAhead = [];
        // More than one question may name: the rest are asked for one by one when a walk reaches them.
        const forgot = dropped.slice(0, PROJECTION_FORGOT_PATHS);
        const walk = this.walk();
        const t0 = performance.now();
        const answer = await this.ask({ op: "list", path, ...(forgot.length ? { forgot } : {}), ...(walk ? { walk } : {}) });
        let r: ProjectionListing;
        try {
          r = JSON.parse(Buffer.from(unpacked(new Uint8Array(await answer.arrayBuffer()))).toString("utf8")) as ProjectionListing;
        } catch (e) {
          // An answer that is not a listing is an I/O error with its reason kept, not an exception with none.
          this.lastFailure = `the listing could not be read (${(e as Error).message})`;
          this.stats.failed++;
          throw new P9Error(ERRNO.EIO);
        }
        this.stats.listMs += Math.round(performance.now() - t0);
        this.batch++;
        const own = r?.dirs?.[path];
        if (!Array.isArray(own)) throw new P9Error(ERRNO.EIO);
        const kids = this.adopt(d, own);
        d.opened = true;
        // Directories near it came along (below it, beside it, further up), each after its parent.
        for (const [rel, entries] of Object.entries(r.dirs)) {
          if (rel === path || !rel || !Array.isArray(entries)) continue;
          let at: Node | undefined = this.root;
          for (const name of rel.split("/")) at = at?.kids?.get(name);
          if (at && at.t === "d" && !at.kids && !this.listing.has(at)) this.adopt(at, entries);
          // Held already, and in this answer again: it is ahead of the walk that asked, as what the answer brought new is.
          else if (at?.kids) at.batch = this.batch;
          else if (!at && this.early.size < EARLY_MAX) this.early.set(rel, entries);
        }
        if (typeof r.next === "string" && r.next && walk === "deep") {
          this.prefetchNext = r.next;
          this.prefetchBatch = this.batch;
        }
        this.forget(d);
        return kids;
      })();
      this.listing.set(d, p);
      p.finally(() => this.listing.delete(d)).catch(() => {});
    }
    return p;
  }

  // ---- what changed on the person's computer ----

  private polledAt = Number.NEGATIVE_INFINITY;
  private lastUseAt = Number.NEGATIVE_INFINITY;
  private quietUntil = 0;
  private polling: Promise<void> | null = null;
  private since = "";
  private away = false;
  private markGen = 0;
  /** Directories currently marked stale (`marks !== seen`). */
  private readonly staleDirs = new Set<Node>();
  /** True after a `changes` response with `all: true` marked multiple held directories stale. */
  private staleAll = false;
  private readonly relisting = new Map<Node, Promise<Map<string, Node>>>();
  /** Called when a question found something changed (the mount whose kernel never asks again lets go of what it holds). */
  onChanged?: () => void;

  /**
   * Before a call is answered: ask the computer what changed, unless it was asked within `FRESH_MS`. After a
   * pause in the folder's use the call waits for the answer (briefly: a slow one is applied when it comes), so
   * what is answered next is about the folder as it is now. A computer that is away is asked seldom, and nothing
   * waits for it.
   */
  fresh(): Promise<void> | undefined {
    const now = performance.now();
    const idle = now - this.lastUseAt >= FRESH_BLOCK_MS;
    this.lastUseAt = now;
    if (now - this.polledAt < FRESH_MS || now < this.quietUntil) return undefined;
    const p = this.polling ?? this.startPoll();
    if (this.away || (!idle && this.polledAt !== Number.NEGATIVE_INFINITY)) return undefined;
    return Promise.race([p, new Promise<void>((r) => setTimeout(r, FRESH_WAIT_MS))]);
  }

  private askAgain = false;
  private startPoll(): Promise<void> {
    const p: Promise<void> = this.poll().finally(() => {
      if (this.polling !== p) return;
      this.polling = null;
      // Told of a change while this one was on its way: its answer may be from before it.
      if (this.askAgain) {
        this.askAgain = false;
        void this.startPoll();
      }
    });
    this.polling = p;
    return p;
  }

  /**
   * The computer said something changed: ask what now, whatever was asked lately. `anew` (the machine just woke): a
   * question still on its way is from before the machine slept and will not be answered; it is not waited for.
   */
  askNow(anew = false): Promise<void> {
    this.quietUntil = 0;
    if (anew) this.polling = null;
    if (!this.polling) return this.startPoll();
    this.askAgain = true;
    return this.polling;
  }

  private async poll(): Promise<void> {
    const t0 = performance.now();
    try {
      const r = await this.fetcher({ op: "changes", since: this.since });
      if (!r.ok) {
        // 400: a control plane that does not know the question. Anything else: the computer is away, or does not know it.
        this.quietUntil = performance.now() + (r.status === 400 ? UNKNOWN_MS : AWAY_MS);
        this.away = true;
        await r.arrayBuffer().catch(() => {});
        return;
      }
      const c = JSON.parse(Buffer.from(unpacked(new Uint8Array(await r.arrayBuffer()))).toString("utf8")) as ProjectionChanges;
      if (!c || typeof c.at !== "string") throw new Error("not an answer");
      this.away = false;
      this.since = c.at;
      // From when it was asked: what changed while the answer was on its way is in the next one.
      this.polledAt = t0;
      this.stats.polls++;
      let marked = 0;
      if (c.all) {
        this.markGen++;
        for (const d of this.held.keys()) marked += this.mark(d);
        if (this.staleDirs.size > 1) this.staleAll = true;
      } else {
        const dirs = Array.isArray(c.dirs) ? c.dirs : [];
        if (dirs.length) this.markGen++;
        for (const rel of dirs) {
          let at: Node | undefined = this.root;
          if (rel) for (const name of String(rel).split("/")) at = at?.kids?.get(name);
          if (at?.kids) marked += this.mark(at);
        }
      }
      if (marked) {
        this.stats.changed += marked;
        this.onChanged?.();
      }
    } catch {
      this.quietUntil = performance.now() + AWAY_MS;
      this.away = true;
    }
  }

  /** Something changed in `d` on the computer: the kernel sees its count moved, and the next call about it reads it again. */
  private mark(d: Node): number {
    const was = (d.marks ?? 0) !== (d.seen ?? 0);
    d.rev = (d.rev ?? 0) + 1;
    d.marks = (d.marks ?? 0) + 1;
    d.markGen = this.markGen;
    d.staleTried = undefined;
    this.staleDirs.add(d);
    return was ? 0 : 1;
  }

  private clearStale(d: Node) {
    this.staleDirs.delete(d);
    if (!this.staleDirs.size) this.staleAll = false;
  }

  /** Whether `d`'s entries are to be read again now: something changed in it, and the last try did not just fail. */
  private old(d: Node): boolean {
    return (d.marks ?? 0) !== (d.seen ?? 0) && !(d.staleTried !== undefined && performance.now() - d.staleTried < STALE_RETRY_MS);
  }

  /**
   * Use a batched `list` (instead of single-directory `only: true`) when a broad invalidation (`all: true` or many
   * stale dirs, or stale children under `d`) is pending, so walking a tree after a bridge failover / FSEvents overflow
   * refreshes hundreds of directories per RPC with `walk`/`ready`/prefetch instead of one serial RTT per directory.
   */
  private shouldBatchRelist(d: Node): boolean {
    if (this.staleDirs.size <= 1) return false;
    if (this.staleAll || this.staleDirs.size > 4) return true;
    if (d.kids) {
      for (const k of d.kids.values()) if (k.t === "d" && k.kids && this.old(k)) return true;
    }
    return false;
  }

  /** Lay `own` over `d.kids` in place so existing inodes survive, changed files drop cached bytes, and removed entries are discarded. */
  private merge(d: Node, own: ProjectedEntry[], seenAt: number): Map<string, Node> {
    this.stats.relists++;
    const old = d.kids!;
    const kids = new Map<string, Node>();
    for (const e of own) {
      if (!e || typeof e.n !== "string" || !e.n || e.n === "." || e.n === ".." || e.n.includes("/") || e.n.includes("\0")) continue;
      const was = old.get(e.n);
      const t = e.t === "d" || e.t === "l" ? e.t : "f";
      if (!was || was.t !== t) {
        kids.set(e.n, this.node(e, d));
        continue;
      }
      const ms = Number(e.mt) || 0;
      const mtime = Math.floor(ms / 1000);
      const mtimeNs = Math.floor(ms % 1000) * 1e6;
      const size = Math.max(0, Number(e.s) || 0);
      const link = t === "l" ? String(e.l ?? "") : undefined;
      const differs = was.mtime !== mtime || was.mtimeNs !== mtimeNs || (t !== "d" && was.size !== size) || was.link !== link;
      was.mode = Number(e.m) & 0o7777;
      if (differs) {
        was.mtime = mtime;
        was.mtimeNs = mtimeNs;
        if (t !== "d") was.size = size;
        if (link !== undefined) was.link = link;
        was.rev = (was.rev ?? 0) + 1;
        if (t === "f") this.dropBytes(was);
      }
      kids.set(e.n, was);
    }
    for (const [name, was] of old) if (kids.get(name) !== was) this.discard(was);
    this.stats.nodes += kids.size - old.size;
    d.kids = kids;
    d.lower = undefined;
    d.dirs = undefined;
    d.swept = false;
    d.readHere = 0;
    if (seenAt >= (d.seen ?? 0)) d.seen = seenAt;
    if ((d.marks ?? 0) === (d.seen ?? 0)) this.clearStale(d);
    d.staleTried = undefined;
    d.batch = this.batch;
    return kids;
  }

  /**
   * `d`'s entries read again from the computer, laid over what is held: a name that is still there keeps its
   * node (the kernel's handle to it stays good) and takes its size and time now; a file that changed drops
   * the bytes kept of it; a name that went is gone, with all below it; a new name is a new node. A computer
   * that does not answer leaves `d` as it was, to be tried again later.
   */
  private relist(d: Node): Promise<Map<string, Node>> {
    let p = this.relisting.get(d);
    if (p) return p;
    p = (async () => {
      const path = this.pathOf(d);
      const batched = this.shouldBatchRelist(d);
      // What is marked while the answer is on its way is read again after it: the answer may be from before.
      const at = d.marks ?? 0;
      const beforeGen = this.markGen;
      const walk = batched ? this.walk() : undefined;
      const dropped = batched ? this.forgotAhead : [];
      if (batched) this.forgotAhead = [];
      const forgot = dropped.slice(0, PROJECTION_FORGOT_PATHS);
      let r: ProjectionListing | undefined;
      let own: ProjectedEntry[] | undefined;
      let missing = false;
      try {
        const ask: ProjectionFetch = batched
          ? { op: "list", path, ...(forgot.length ? { forgot } : {}), ...(walk ? { walk } : {}) }
          : { op: "list", path, only: true };
        const answer = await this.ask(ask);
        r = JSON.parse(Buffer.from(unpacked(new Uint8Array(await answer.arrayBuffer()))).toString("utf8")) as ProjectionListing;
        own = r?.dirs?.[path];
      } catch (e) {
        if (batched && dropped.length) this.forgotAhead.push(...dropped);
        // The directory itself went (or is one no more): it has no names now, and the one above it says the rest.
        missing = e instanceof P9Error && (e.errno === ERRNO.ENOENT || e.errno === ERRNO.ENOTDIR);
      }
      if (d.gone || !d.kids) return d.kids ?? new Map<string, Node>();
      if (missing) own = [];
      if (!Array.isArray(own)) {
        d.staleTried = performance.now();
        return d.kids;
      }
      if (batched) this.batch++;
      const kids = this.merge(d, own, at);
      if (batched && r?.dirs) {
        for (const [rel, entries] of Object.entries(r.dirs)) {
          if (rel === path || !rel || !Array.isArray(entries)) continue;
          let target: Node | undefined = this.root;
          for (const name of rel.split("/")) target = target?.kids?.get(name);
          if (target && target.t === "d" && !target.gone) {
            if (target.kids) {
              if (!this.relisting.has(target) && this.old(target) && (target.markGen ?? 0) <= beforeGen) this.merge(target, entries, target.marks ?? 0);
              else target.batch = this.batch;
            } else if (!this.listing.has(target)) this.adopt(target, entries);
          } else if (!target && this.early.size < EARLY_MAX) this.early.set(rel, entries);
        }
        if (typeof r.next === "string" && r.next && walk === "deep") {
          this.prefetchNext = r.next;
          this.prefetchBatch = this.batch;
        }
        this.forget(d);
      }
      return kids;
    })();
    this.relisting.set(d, p);
    p.finally(() => this.relisting.delete(d)).catch(() => {});
    return p;
  }

  /** The bytes kept of a file are of a version it no longer has. */
  private dropBytes(n: Node) {
    n.gen = (n.gen ?? 0) + 1;
    n.blocks = undefined;
    n.next = undefined;
    n.ahead = 0;
    try {
      rmSync(join(this.cacheDir, String(n.ino)), { force: true });
    } catch {}
  }

  /** `n` is no longer in the folder, nor anything below it. */
  private discard(n: Node) {
    n.gone = true;
    if (n.t === "f") return void this.dropBytes(n);
    if (n.t !== "d") return;
    this.clearStale(n);
    if (n.kids) {
      for (const k of n.kids.values()) this.discard(k);
      this.stats.nodes -= n.kids.size;
      this.held.delete(n);
      if (n.parent?.listedKids) n.parent.listedKids--;
      n.kids = undefined;
    }
    if (n.keptDirs) for (const k of n.keptDirs.values()) this.discard(k);
    n.keptDirs = undefined;
  }

  /**
   * Before `node` is answered about: every directory above it that something changed in is read again, from
   * the top down. False when `node` turns out to be gone.
   */
  current(node: P9Node): Promise<boolean> | boolean {
    const n = node as Node;
    if (n.gone) return false;
    let chain: Node[] | undefined;
    for (let at = n.parent; at; at = at.parent) {
      if (at.gone) return false;
      if (at.kids && this.old(at)) (chain ??= []).push(at);
    }
    if (!chain) return true;
    return (async () => {
      for (const d of chain.reverse()) {
        if (d.gone) return false;
        if (d.kids && this.old(d)) await this.relist(d).catch(() => {});
      }
      return !n.gone;
    })();
  }

  /** The file's cache, opened for one call: a walk over many files must not hold a descriptor for each. */
  private withCache<T>(n: Node, f: (fd: number) => T): T {
    const fd = openSync(join(this.cacheDir, String(n.ino)), n.blocks ? "r+" : "w+");
    n.blocks ??= new Set();
    try {
      return f(fd);
    } finally {
      closeSync(fd);
    }
  }

  /** A block's key while it is on its way: of this version of the file. */
  private key(n: Node, i: number): string {
    return `${n.ino}:${n.gen ?? 0}:${i}`;
  }

  private block(n: Node, i: number): Promise<void> {
    if (n.blocks?.has(i)) return Promise.resolve();
    const coming = this.fetching.get(this.key(n, i));
    if (!coming) return this.run(n, i, 1);
    // A question for many files may come back without this one (it was full, or the file could not be read then): asked for by itself.
    return coming.then(
      () => (n.blocks?.has(i) ? undefined : this.run(n, i, 1)),
      () => (n.blocks?.has(i) ? undefined : this.run(n, i, 1)),
    );
  }

  /** The computer does not know `bulk` (an older one), or the control plane between does not pass it: one `read` per file, as before. */
  private bulkOff = false;
  private bulkRefused = 0;
  private eagerQueue: Node[] = [];
  private eagerTimer: ReturnType<typeof setTimeout> | null = null;
  private eagerRunning = 0;
  private eagerFiles = 0;
  private eagerBytes = 0;

  /** The files of a listing just taken in that are fetched before anything reads them (`eagerFile`). */
  private eager(dir: Node, kids: Map<string, Node>) {
    // During an active deep directory scan (`find`, `du`), skip eager file content prefetches so tens of megabytes of
    // unrequested file reads never saturate the bridge or stall directory listings.
    if (this.bulkOff || this.walk() === "deep" || this.eagerFiles >= EAGER_MAX_FILES || this.eagerBytes >= EAGER_MAX_BYTES) return;
    let parts: string[] | undefined;
    for (const k of kids.values()) {
      if (k.t !== "f" || k.blocks || !k.size || k.size > PROJECTION_BULK_FILE_BYTES) continue;
      parts ??= this.pathOf(dir).split("/").filter(Boolean);
      if (!eagerFile(parts, k.name, k.size)) continue;
      if (this.eagerFiles >= EAGER_MAX_FILES || this.eagerBytes + k.size > EAGER_MAX_BYTES) break;
      this.eagerFiles++;
      this.eagerBytes += k.size;
      this.eagerQueue.push(k);
    }
    // One answer brings many directories: they are all in before the questions go.
    if (this.eagerQueue.length && !this.eagerTimer) this.eagerTimer = setTimeout(() => this.eagerFlush(), 2);
  }

  private eagerFlush() {
    this.eagerTimer = null;
    if (this.bulkOff) {
      this.eagerQueue = [];
      return;
    }
    // Let active demand directory listings finish before firing background eager file fetches.
    if (this.eagerQueue.length && this.listing.size > 0) {
      this.eagerTimer = setTimeout(() => this.eagerFlush(), 20);
      return;
    }
    while (this.eagerQueue.length && this.eagerRunning < EAGER_PARALLEL && !this.bulkOff) {
      const batch: Node[] = [];
      let bytes = 0;
      while (this.eagerQueue.length && batch.length < BULK_FILES) {
        const n = this.eagerQueue[0]!;
        if (batch.length && bytes + n.size > BULK_BYTES) break;
        this.eagerQueue.shift();
        if (n.blocks || this.fetching.has(this.key(n, 0))) continue;
        batch.push(n);
        bytes += n.size;
      }
      if (!batch.length) continue;
      this.eagerRunning++;
      this.stats.eager += batch.length;
      this.bulk(batch, true)
        .catch(() => {})
        .finally(() => {
          this.eagerRunning--;
          this.eagerFlush();
        });
    }
    if (this.bulkOff) this.eagerQueue = [];
  }

  /** Nothing is being fetched ahead any more (for tests, and a start that waits for what it prefetches). */
  async settled(): Promise<void> {
    while (this.eagerTimer || this.eagerRunning || this.eagerQueue.length) await new Promise((r) => setTimeout(r, 5));
  }

  /**
   * `files` (each no bigger than a block, none held or on its way) in one question. Each is kept as its first
   * block; what the answer leaves out stays unfetched. False: the computer does not answer such questions.
   */
  private bulk(files: Node[], lowPriority = false): Promise<boolean> {
    if (this.bulkOff || !files.length) return Promise.resolve(false);
    const byPath = new Map<string, Node>();
    for (const n of files) byPath.set(this.pathOf(n), n);
    // Each file's version when asked: bytes of a file that changed on the computer meanwhile are not kept.
    const gens = new Map<Node, number>();
    for (const n of files) gens.set(n, n.gen ?? 0);
    const p = (async () => {
      let answer: ProjectionBulk;
      try {
        const r = await this.ask({ op: "bulk", path: "", paths: [...byPath.keys()] }, lowPriority);
        answer = JSON.parse(Buffer.from(unpacked(new Uint8Array(await r.arrayBuffer()))).toString("utf8")) as ProjectionBulk;
        if (!answer || typeof answer.files !== "object" || answer.files === null) throw new Error("not a bulk answer");
      } catch {
        // Not known there (an older computer, or control plane): after a second refusal with no answer ever, each
        // file is asked for by itself from here on. One that has answered before only lost this question.
        if (!this.stats.bulks && ++this.bulkRefused >= 2) this.bulkOff = true;
        return false;
      }
      this.stats.bulks++;
      let written = 0;
      for (const [path, b64] of Object.entries(answer.files)) {
        const n = byPath.get(path);
        if (!n || n.blocks?.has(0) || typeof b64 !== "string" || (n.gen ?? 0) !== gens.get(n)) continue;
        const data = Buffer.from(b64, "base64");
        // A file that grew past a block since it was listed is not whole here: left to `read`.
        if (n.size > BLOCK) continue;
        this.withCache(n, (fd) => data.length && writeSync(fd, data, 0, Math.min(data.length, BLOCK), 0));
        n.blocks!.add(0);
        this.stats.bulkFiles++;
        this.stats.bytes += data.length;
        // Yield periodically so writing a large bulk batch never stalls NFSv4 calls on this event loop.
        if ((++written & 63) === 0) await new Promise<void>((r) => setImmediate(r));
      }
      return true;
    })();
    const done = p.then(() => {});
    for (const n of files) {
      const key = this.key(n, 0);
      this.fetching.set(key, done);
      done.finally(() => this.fetching.get(key) === done && this.fetching.delete(key)).catch(() => {});
    }
    return p;
  }

  /** Blocks `i`..`i + count - 1` in one question to the computer. */
  private run(n: Node, i: number, count: number): Promise<void> {
    const off = i * BLOCK;
    const len = Math.min(count * BLOCK, n.size - off);
    const gen = n.gen ?? 0;
    const p = (async () => {
      const got = new Uint8Array(await (await this.ask({ op: "read", path: this.pathOf(n), off, len })).arrayBuffer());
      // The file changed on the computer while these were on their way: they may be of either version, and are not kept.
      if ((n.gen ?? 0) !== gen) return;
      // Only an answer that is not the bytes asked for is looked at: a file that is itself gzip comes whole, at its own length.
      const data = got.length === len ? got : unpacked(got);
      // A file that got shorter on the computer since it was listed reads as zeros past its new end.
      this.withCache(n, (fd) => data.length && writeSync(fd, data, 0, Math.min(data.length, len), off));
      for (let k = 0; k < count; k++) n.blocks!.add(i + k);
      this.stats.reads++;
      this.stats.bytes += data.length;
    })();
    for (let k = 0; k < count; k++) {
      const key = this.key(n, i + k);
      this.fetching.set(key, p);
      p.finally(() => this.fetching.get(key) === p && this.fetching.delete(key)).catch(() => {});
    }
    return p;
  }

  /** Blocks `from`..`to` that are neither here nor on their way, asked for in as few questions as `RUN` allows. */
  private want(n: Node, from: number, to: number): void {
    for (let i = from; i <= to; ) {
      if (n.blocks?.has(i) || this.fetching.has(this.key(n, i))) {
        i++;
        continue;
      }
      let count = 1;
      while (count < RUN && i + count <= to && !n.blocks?.has(i + count) && !this.fetching.has(this.key(n, i + count))) count++;
      this.run(n, i, count).catch(() => {});
      i += count;
    }
  }

  /**
   * The second file read in a directory is usually not the last (a search, a build, an editor
   * opening a package): the directory's other small files are fetched too, in the background,
   * so each later read is already here instead of one more question to the computer.
   */
  private sweep(n: Node) {
    const dir = n.parent;
    if (!dir?.kids || dir.swept || n.blocks) return;
    dir.readHere = (dir.readHere ?? 0) + 1;
    if (dir.readHere < 2) return;
    dir.swept = true;
    let budget = AHEAD_DIR_BYTES;
    const rest: Node[] = [];
    for (const k of dir.kids.values()) {
      if (k === n || k.t !== "f" || k.blocks || !k.size || k.size > AHEAD_FILE_BYTES || (budget -= k.size) < 0) continue;
      if (this.fetching.has(this.key(k, 0))) continue;
      this.stats.ahead++;
      rest.push(k);
    }
    const each = (files: Node[]) => { for (const k of files) this.block(k, 0).catch(() => {}); }; // prettier-ignore
    if (this.bulkOff || rest.length < 2) return each(rest);
    // Many to a question; a computer that does not answer such questions is asked for each, as before.
    for (let i = 0; i < rest.length; ) {
      const batch: Node[] = [];
      let bytes = 0;
      while (i < rest.length && batch.length < BULK_FILES && (!batch.length || bytes + rest[i]!.size <= BULK_BYTES)) bytes += rest[i]!.size, batch.push(rest[i++]!);
      void this.bulk(batch).then((ok) => { if (!ok) each(batch.filter((k) => !k.blocks?.has(0))); }); // prettier-ignore
    }
  }

  async read(file: P9Node, off: number, len: number): Promise<Uint8Array> {
    const n = file as Node;
    this.activeReads++;
    this.lastReadAt = performance.now();
    try {
      // A file that changes on the computer while it is read is read again from its new version, a few times at most.
      for (let tries = 0; ; tries++) {
        const gen = n.gen ?? 0;
        const out = await this.readNow(n, off, len);
        if ((n.gen ?? 0) === gen || tries >= 3) return out;
      }
    } finally {
      this.activeReads--;
      this.lastReadAt = performance.now();
    }
  }

  private async readNow(n: Node, off: number, len: number): Promise<Uint8Array> {
    const end = Math.min(n.size, off + len);
    if (off >= end) return new Uint8Array(0);
    this.sweep(n);
    const first = Math.floor(off / BLOCK);
    const last = Math.floor((end - 1) / BLOCK);
    this.want(n, first, last);
    // git's maps are read a page here and a page there, each of which was a question that waited for the one
    // before it: all of such a file is asked for at its first read, a few questions side by side.
    if (n.whole !== (n.gen ?? 0) && n.size > BLOCK && n.size <= WHOLE_BYTES && this.wholeBytes + n.size <= WHOLE_MAX_BYTES && gitMap(this.pathOf(n))) {
      n.whole = n.gen ?? 0;
      this.wholeBytes += n.size;
      this.stats.whole++;
      this.want(n, 0, Math.ceil(n.size / BLOCK) - 1);
    }
    // A read that goes on where the last one ended is a file read through: more comes ahead of it,
    // twice as much each time. A read anywhere else (a pack's index, a database) brings only its own blocks.
    n.ahead = off === (n.next ?? 0) ? Math.min(Math.max(1, (n.ahead ?? 0) * 2), RUN) : 0;
    n.next = end;
    const blocks = Math.ceil(n.size / BLOCK);
    if (n.ahead && last + 1 < blocks) this.want(n, last + 1, Math.min(blocks - 1, last + n.ahead));
    const need: Promise<void>[] = [];
    for (let i = first; i <= last; i++) need.push(this.block(n, i));
    await Promise.all(need);
    const out = new Uint8Array(end - off);
    this.withCache(n, (fd) => {
      for (let got = 0; got < out.length; ) {
        const r = readSync(fd, out, got, out.length - got, off + got);
        if (r <= 0) break; // past what the sparse file holds: zeros
        got += r;
      }
    });
    return out;
  }

  // ---- what the hydrator asks (projection-hydrate.ts): the rest of the folder, fetched behind the chat ----

  /** The computer did not answer the last time it was asked what changed. */
  isAway(): boolean {
    return this.away;
  }

  /** True while foreground walks, listings, relists, or reads are active or ran within `quietMs`. */
  busy(quietMs: number): boolean {
    if (this.listing.size > 0 || this.relisting.size > 0 || this.activeReads > 0) return true;
    const now = performance.now();
    return now - this.lastOpenedAt < quietMs || now - this.lastReadAt < quietMs;
  }

  /** `node` is still part of the tree held here: not gone, and under no directory whose entries were forgotten. */
  attached(node: P9Node): boolean {
    for (let n = node as Node; n.parent; n = n.parent) if (n.gone || n.parent.kids?.get(n.name) !== n) return false;
    return true;
  }

  /** `dir`'s entries are held: `children` answers without a question to the computer, unless something changed in it. */
  listed(dir: P9Node): boolean {
    return (dir as Node).kids !== undefined;
  }

  /** Bytes of `file` not kept on this machine yet, to the block. */
  missing(file: P9Node): number {
    const n = file as Node;
    if (n.t !== "f" || n.gone || !n.size) return 0;
    const blocks = Math.ceil(n.size / BLOCK);
    const have = n.blocks?.size ?? 0;
    return have >= blocks ? 0 : Math.min(n.size, (blocks - have) * BLOCK);
  }

  /**
   * What is missing of `files` is fetched and kept, about `budget` bytes of it, one question at a time: files of
   * a block or less many to a question (`bulk`), a bigger one run by run. Nothing a reader asked for is asked
   * twice. A file that cannot be read on the computer is left as it is. False: the computer did not answer.
   */
  async fill(files: readonly P9Node[], budget: number): Promise<boolean> {
    const lost = (e: unknown) => !(e instanceof P9Error) || e.errno === ERRNO.EIO;
    const small: Node[] = [];
    for (const f of files) {
      const n = f as Node;
      if (n.t !== "f" || n.gone || !n.size) continue;
      if (n.size <= BLOCK && n.size <= PROJECTION_BULK_FILE_BYTES) {
        if (!n.blocks?.has(0) && !this.fetching.has(this.key(n, 0))) small.push(n);
        continue;
      }
      const blocks = Math.ceil(n.size / BLOCK);
      const gen = n.gen ?? 0;
      for (let i = 0; i < blocks && budget > 0 && !n.gone && (n.gen ?? 0) === gen; ) {
        if (n.blocks?.has(i) || this.fetching.has(this.key(n, i))) {
          i++;
          continue;
        }
        let count = 1;
        while (count < RUN && i + count < blocks && count * BLOCK < budget && !n.blocks?.has(i + count) && !this.fetching.has(this.key(n, i + count))) count++;
        try {
          await this.run(n, i, count);
        } catch (e) {
          if (lost(e)) return false;
          break;
        }
        budget -= count * BLOCK;
        i += count;
      }
    }
    for (let i = 0; i < small.length && budget > 0; ) {
      const batch: Node[] = [];
      let bytes = 0;
      while (i < small.length && batch.length < BULK_FILES && (!batch.length || bytes + small[i]!.size <= BULK_BYTES)) bytes += small[i]!.size, batch.push(small[i++]!);
      budget -= bytes;
      // A computer that does not know `bulk` is asked for each file; one that knows it and did not answer is away.
      if (!(await this.bulk(batch)) && !this.bulkOff) return false;
      for (const n of batch) {
        if (n.blocks?.has(0) || n.gone || n.size > BLOCK) continue;
        try {
          await this.block(n, 0);
        } catch (e) {
          if (lost(e)) return false;
        }
      }
    }
    return true;
  }
}

/** A mount or a setting never runs longer than this: a kernel that does not answer fails the start in words. */
const RUN_MS = 90_000;
function run(cmd: string[]): Promise<{ code: number; out: string }> {
  return new Promise((resolve) => {
    const p = spawn(cmd[0]!, cmd.slice(1), { stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    const late = setTimeout(() => {
      out += `\nno answer in ${RUN_MS / 1000} s`;
      p.kill("SIGKILL");
    }, RUN_MS);
    const end = (code: number) => {
      clearTimeout(late);
      resolve({ code, out });
    };
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (out += d));
    p.on("error", (e) => {
      out = e.message;
      end(127);
    });
    p.on("close", (code) => end(code ?? 1));
  });
}

/** As root: the machine user may `sudo` without a password; a machine agent that is root needs none. */
const root = (cmd: string[]) => run(process.getuid?.() === 0 ? cmd : ["sudo", "-n", ...cmd]);

const safe = (s: string) => s.replace(/[^A-Za-z0-9._ -]/g, "-").replace(/^[.\s]+/, "") || "folder";

/**
 * While the agent is parked ahead of a provider pause, projection traffic stops completely: any in-flight HTTP
 * fetch to the control plane is aborted (so its reply does not hit the paused VM seconds later and wake it),
 * and background polling and hydration wait until the agent unparks on resume.
 */
let projectionParked = false;
let parkAbort = new AbortController();
const unparkWaiters = new Set<() => void>();

export function projectionPark(): void {
  if (projectionParked) return;
  projectionParked = true;
  parkAbort.abort(new Error("machine parked"));
}

export function projectionUnpark(): void {
  if (!projectionParked) return;
  projectionParked = false;
  parkAbort = new AbortController();
  for (const w of unparkWaiters) w();
  unparkWaiters.clear();
  for (const m of mounted.values()) void m.tree.askNow(true);
}

export function isProjectionParked(): boolean {
  return projectionParked;
}

export function waitProjectionUnpark(): Promise<void> {
  return projectionParked ? new Promise((r) => unparkWaiters.add(r)) : Promise.resolve();
}

/** Asks the control plane this machine is linked to, with its link token. */
export function controlFetcher(id: string): Fetcher {
  return (ask) => {
    if (projectionParked) return Promise.reject(new Error("machine parked"));
    const me = controlIdentity();
    const url = `${controlHttpBase(me.controlUrl)}/v1/folders/machine/${encodeURIComponent(id)}/fetch?machine=${encodeURIComponent(me.machineId)}&token=${encodeURIComponent(me.token)}`;
    return fetch(url, { method: "POST", body: JSON.stringify(ask), signal: AbortSignal.any([AbortSignal.timeout(PROJECTION_FETCH_MS + 5000), parkAbort.signal]) });
  };
}

/**
 * How this machine's kernel can mount a folder this process serves, by what `/proc/filesystems` says it
 * mounts: NFSv4 where it has it (the standard image's kernel has the NFSv4 client, and neither 9p nor FUSE),
 * else 9p. `CLOUD_TS_PROJECTION_TRANSPORT` names one outright. Null: neither, and no folder is
 * projected here.
 */
export function projectionTransport(filesystems: string, env: Record<string, string | undefined> = process.env): FolderTransport | null {
  const asked = env.CLOUD_TS_PROJECTION_TRANSPORT;
  if (asked === "9p" || asked === "nfs4") return asked;
  const has = new Set(filesystems.split("\n").map((l) => l.trim().split(/\s+/).pop()));
  // NFSv4 first: its kernel client asks about a directory again every second, so what changes on the person's
  // computer shows by itself. 9p's (`cache=loose`) never asks again; it is for a kernel that has nothing else.
  if (has.has("nfs4")) return "nfs4";
  if (has.has("9p")) return "9p";
  return null;
}

/** The mount of the read-only folder. NFS: by its options alone (`-i`), without the mount.nfs helper the image does not have. */
export function lowerMount(t: FolderTransport, at: { sock: string; port: number }, lower: string): string[] {
  if (t === "9p") return ["mount", "-t", "9p", "-o", `trans=unix,version=9p2000.L,cache=loose,ro,access=any,msize=${P9_MSIZE}`, at.sock, lower];
  const opts = [
    "ro",
    "vers=4.0",
    "proto=tcp",
    `port=${at.port}`,
    "addr=127.0.0.1",
    "clientaddr=127.0.0.1",
    "sec=sys",
    // A file server that is gone (this process ended) fails a read within a minute or two; it never hangs one.
    "soft",
    "timeo=300",
    "retrans=1",
    // The kernel asks about a directory again after a second: one whose count of changes moved (`Nfs4.change`) has
    // its names looked up again, and each brings its file's size and time now, so a file's own stat is kept longer
    // (a path is how a file is nearly always reached; one held open is asked about after `acregmin`).
    "acdirmin=1",
    "acdirmax=1",
    "acregmin=10",
    "acregmax=300",
    "lookupcache=all",
    "rsize=1048576",
    // Two folders are two servers on one address: each mount keeps its own.
    "nosharecache",
  ];
  return ["mount", "-i", "-t", "nfs4", "-o", opts.join(","), "127.0.0.1:/", lower];
}

/** A kernel may have NFSv4 or 9p as a module it has not loaded: the list shows it only once it is. */
async function kernelFilesystems(): Promise<string> {
  const read = () => {
    try {
      return readFileSync("/proc/filesystems", "utf8");
    } catch {
      return "";
    }
  };
  if (/\bnfs4\b/.test(read())) return read();
  await root(["modprobe", "-q", "nfs4"]);
  if (!/\b(nfs4|9p)\b/.test(read())) await root(["modprobe", "-q", "9p"]);
  return read();
}

type ExecRoot = (cmd: string[]) => Promise<{ code: number; out: string }>;
type Server = { port?: number; count: { ops: number; faults: number; fids: number }; stop(): void };
type Mounted = { server: Server; tree: ProjectedTree; dest: string; lower: string; transport: FolderTransport; execRoot: ExecRoot };
const mounted = new Map<string, Mounted>();
const stops = new Map<string, () => void>();

/** Loopback TCP ports of this process's projection servers. */
export function projectionPorts(): number[] {
  const ports: number[] = [];
  for (const m of mounted.values()) {
    const port = m.server.port;
    if (typeof port === "number" && port > 0) ports.push(port);
  }
  return ports;
}

/** Whether `path` lies at or under any currently mounted projected folder. */
export function isProjectedPath(path: string): boolean {
  for (const m of mounted.values()) {
    if (path === m.dest || path.startsWith(`${m.dest}/`)) return true;
  }
  return false;
}

/** The person's computer said something changed in the projected folder `id`: ask what. */
export function projectionChanged(id: unknown): void {
  if (typeof id === "string") void mounted.get(id)?.tree.askNow();
}

/** Show the projected folder `b.id` as the session's folder; the path is the session's cwd. */

/**
 * Git's settings on a machine that shows a projected folder (`git config --system`, so every repository in it).
 * - `core.checkStat` / `core.trustctime`: the index was written on the person's computer; only size and modified
 *   time carry over, and with these git compares those and reads no file.
 * - `core.untrackedCache false`: the cache trusts a directory's modified time to say nothing was added, and a
 *   projected directory's does not move when the person's computer adds a file, so `git status` left out a file
 *   made there that `ls` showed (2026-12-06; the machine image turns the cache on).
 * - `gc.auto` / `maintenance.auto`: no repack after a commit.
 */
export const PROJECTED_GIT_CONFIG: readonly (readonly [string, string])[] = [
  ["core.checkStat", "minimal"],
  ["core.trustctime", "false"],
  ["core.untrackedCache", "false"],
  ["gc.auto", "0"],
  ["maintenance.auto", "false"],
];
let systemGitConfigured = false;
function hasProjectedGitConfig(): boolean {
  if (systemGitConfigured) return true;
  try {
    const text = readFileSync("/etc/gitconfig", "utf8");
    const ok = PROJECTED_GIT_CONFIG.every(([k, v]) => {
      const key = k.slice(k.indexOf(".") + 1);
      return new RegExp(`^\\s*${key}\\s*=\\s*${v}\\s*$`, "im").test(text);
    });
    if (ok) systemGitConfigured = true;
    return ok;
  } catch {
    return false;
  }
}
export type ProjectFolderOpts = {
  again?: boolean;
  /** For tests: override the platform, privileged command runner, kernel fs list and directory maker. */
  platform?: string;
  execRoot?: ExecRoot;
  filesystems?: () => Promise<string>;
  mkdir?: (path: string) => void;
};

export async function projectFolder(b: MachineFolderProjectRequest, api: MachineApi, fetcher: Fetcher = controlFetcher(b.id), o: ProjectFolderOpts = {}): Promise<MachineFolderRestoreResponse> {
  const t0 = performance.now();
  if ((o.platform ?? process.platform) !== "linux") throw new Error("a folder this big is shown from the person's computer as it is read, which needs a Linux machine");
  const runRoot = o.execRoot ?? root;
  const mk = o.mkdir ?? ((d: string) => mkdirSync(d, { recursive: true }));
  const id = safe(b.id);
  const base = join(api.home, ".cloud-ts", "projection", id);
  const [lower, upper, work, cache] = ["lower", "upper", "work", "cache"].map((d) => join(base, d)) as [string, string, string, string];
  // The chat's folder under ~/chats says the folder is this chat's (`showAgain`); the folder itself is shown at its path
  // from home, as on the person's computer, when the machine has that path free (home-path.ts).
  mk(join(api.chatsDir, "folders", safe(b.sessionId)));
  const dest = chatFolderPath({ home: api.home, chatsDir: api.chatsDir, sessionId: b.sessionId, name: b.projection.name, from: b.projection.home });
  const transport = projectionTransport(await (o.filesystems ?? kernelFilesystems)());
  // Said before anything is mounted or asked of the person's computer: the copy takes a folder up to its caps, and nothing here takes this one.
  if (!transport)
    throw new Error(
      `this machine cannot show a folder from the person's computer as it is read (its kernel mounts neither 9p nor NFSv4), and ${b.projection.name} is over what is copied to a machine (${FOLDER_MAX_BYTES / (1024 * 1024)} MB, ${FOLDER_MAX_FILES} files). Start the chat in a smaller folder, or on a repository cloned on the machine.`,
    );
  const me = userInfo();
  // Shown again by an agent that started anew: what the one before left mounted has no file server behind it
  // (every call on it waits for the dead server and then fails — even `mkdirSync(lower)` hangs ~106 s on a dead
  // NFSv4 mount and throws EEXIST), so it is let go of FIRST, before creating or touching those directories.
  // What the agent wrote (`upper`) is kept; orphaned cache files from the prior process are dropped since inode
  // numbers start anew.
  if (o.again) {
    await runRoot(["umount", "-l", dest]);
    await runRoot(["umount", "-l", lower]);
    rmSync(cache, { recursive: true, force: true });
  }
  for (const d of [lower, upper, work, cache, dest]) mk(d);
  const tree = new ProjectedTree(b.projection, fetcher, cache);
  const sock = join(base, "9p.sock");
  const ids = { uid: me.uid, gid: me.gid };
  const nfs = transport === "nfs4" ? serveNfs4(tree, ids) : null;
  const server: Server = nfs ?? serveP9(tree, sock, ids);
  let destMounted = false;
  let lowerMounted = false;
  const fail = async (what: string, out: string): Promise<never> => {
    if (destMounted) await runRoot(["umount", "-l", dest]);
    if (lowerMounted) await runRoot(["umount", "-l", lower]);
    server.stop();
    throw new Error(`${what} failed: ${out.trim().split("\n").slice(-2).join(" ") || "no output"}`);
  };
  // Start the initial root listing before the mounts so it warms the tree in parallel. The mount and system git config
  // are enough to make the cwd usable, so the listing stays in the background and a slow computer never delays the
  // first prompt. Shown again has no link to warm yet and starts reading once the computer is reachable.
  const rootReady = o.again ? null : tree.children(tree.root).catch(() => {});
  // A repository in the folder has an index written on the person's computer: its inode, device, owner and
  // change-time fields can never match here, and git would read every file's bytes to compare. With these settings
  // it compares what does carry over (size and modified time), so `git status` reads no file, and commits never repack.
  // Apply all settings in one privileged call (and skip when already present in `/etc/gitconfig`), in parallel with mounts.
  const gitConfig =
    !o.execRoot && hasProjectedGitConfig()
      ? Promise.resolve()
      : runRoot(["sh", "-c", PROJECTED_GIT_CONFIG.map(([k, v]) => `git config --system ${k} ${v}`).join(" && ")]).then((r) => {
          if (!o.execRoot && r.code === 0) systemGitConfigured = true;
        });
  const low = await runRoot(lowerMount(transport, { sock, port: nfs?.port ?? 0 }, lower));
  if (low.code !== 0) {
    await Promise.allSettled([rootReady, gitConfig]);
    await fail(`mounting the projected folder (${transport})`, low.out);
  }
  lowerMounted = true;
  const ov = await runRoot(["mount", "-t", "overlay", "overlay", "-o", `lowerdir=${lower},upperdir=${upper},workdir=${work}`, dest]);
  if (ov.code !== 0) {
    await Promise.allSettled([rootReady, gitConfig]);
    await fail("mounting the chat's folder", ov.out);
  }
  destMounted = true;
  await gitConfig;
  mounted.set(b.id, { server, tree, dest, lower, transport, execRoot: runRoot });
  // What it takes to show the folder again, for an agent of this machine that starts anew (`showAgain`).
  try {
    writeFileSync(join(base, RECORD), JSON.stringify({ sessionId: b.sessionId, id: b.id, projection: b.projection } satisfies MachineFolderProjectRequest));
  } catch {}
  // The rest of the folder comes down behind the chat, so it ends up here whole (projection-hydrate.ts).
  const hydration = startHydration(tree, { cacheDir: cache, ops: () => server.count.ops, parked: isProjectionParked, waitUnpark: waitProjectionUnpark });
  // What the kernel holds that the file server cannot reach is let go of once a change is known, a moment after
  // (`RELEASE_MS`): by then the kernel's NFS client asks about the changed directory again, so a name looked up in
  // between is not remembered as missing a second time.
  let pending: ReturnType<typeof setTimeout> | null = null;
  let again = false;
  const release = () => {
    pending = null;
    // The overlay's own memory of names (one that was missing stays missing there for good): a remount with nothing
    // changed has the kernel drop the names of this mount that nothing is using. 9p: every name and page, of every mount.
    void runRoot(transport === "9p" ? ["sysctl", "-q", "-w", "vm.drop_caches=3"] : ["mount", "-o", "remount", dest]).then(() => {
      if (!again || pending) return;
      again = false;
      pending = setTimeout(release, RELEASE_MS);
    });
  };
  tree.onChanged = () => {
    if (pending) again = true;
    else pending = setTimeout(release, RELEASE_MS);
  };
  // Asked without being told to: after the machine slept (what the computer said meanwhile never came), and now and
  // then while the folder is in use (a word that was lost on the way).
  let ops = -1;
  let asked = performance.now();
  const stopResume = watchResume(
    () => 5000,
    () => void tree.askNow(true),
  );
  const ask = setInterval(() => {
    if (projectionParked) return;
    const now = performance.now();
    const used = server.count.ops !== ops;
    if (transport !== "9p" && now - asked < (used ? BACKGROUND_MS : IDLE_MS)) return;
    ops = server.count.ops;
    asked = now;
    void tree.fresh();
  }, transport === "9p" ? FRESH_MS : BACKGROUND_MS);
  (ask as { unref?: () => void }).unref?.();
  // What the projection did, where a person looking into a slow folder can read it (`stats.json` beside the mounts).
  let last = "";
  let tick = performance.now();
  let stall = 0;
  const watch = setInterval(() => {
    const now = performance.now();
    stall = Math.max(stall, Math.round(now - tick - 250));
    tick = now;
  }, 250);
  let shrunk = 0;
  let shrinks = 0;
  const report = setInterval(() => {
    // The kernel holds on to every name it was told (a `du` or an `ls -l` of everything: every file), and this
    // process to what the kernel holds. Past the cap, or once those names fill a fifth of the machine's memory,
    // the kernel is asked to let go of the ones nothing is using.
    if ((server.count.fids > tree.cap || reclaimableNames() > totalmem() / 5) && performance.now() - shrunk > 60_000) {
      shrunk = performance.now();
      shrinks++;
      void runRoot(["sysctl", "-q", "-w", "vm.drop_caches=2"]);
    }
    const line = JSON.stringify({ transport, ops: server.count.ops, faults: server.count.faults, fids: server.count.fids, shrinks, ...tree.stats, walk: tree.walk() ?? null, lastFailure: tree.lastFailure || null, hydrate: hydration.stats(), cap: tree.cap, stallMs: stall, rssMb: Math.round(process.memoryUsage.rss() / 1e6) });
    if (line === last) return;
    last = line;
    try {
      writeFileSync(join(base, "stats.json"), `${line}\n`);
    } catch {}
  }, 5000);
  for (const t of [watch, report]) (t as { unref?: () => void }).unref?.();
  stops.set(b.id, () => {
    clearInterval(ask);
    clearInterval(watch);
    clearInterval(report);
    stopResume();
    hydration.stop();
    if (pending) clearTimeout(pending);
  });
  return { cwd: dest, ms: Math.round(performance.now() - t0), transport };
}

const RECORD = "request.json";
/** No more folders than this are shown again when the agent starts (the newest ones). */
const AGAIN_MAX = 16;

/** The folders this machine showed, newest first: what each was asked to show (`request.json` beside its mounts). */
export function projectionRecords(home: string): MachineFolderProjectRequest[] {
  const dir = join(home, ".cloud-ts", "projection");
  let names: string[];
  try {
    names = readdirSync(dir);
  } catch {
    return [];
  }
  const found: { at: number; b: MachineFolderProjectRequest }[] = [];
  for (const name of names) {
    const file = join(dir, name, RECORD);
    try {
      const b = JSON.parse(readFileSync(file, "utf8")) as MachineFolderProjectRequest;
      if (typeof b?.id !== "string" || typeof b.sessionId !== "string" || typeof b.projection?.name !== "string" || safe(b.id) !== name) continue;
      found.push({ at: statSync(file).mtimeMs, b });
    } catch {}
  }
  return found.sort((x, y) => y.at - x.at).slice(0, AGAIN_MAX).map((f) => f.b);
}

/** Keep remounts for one session in order so records cannot race on the same chat-folder path. */
function projectionRecordGroups(home: string): MachineFolderProjectRequest[][] {
  const groups = new Map<string, MachineFolderProjectRequest[]>();
  for (const b of projectionRecords(home)) {
    const group = groups.get(b.sessionId);
    if (group) group.push(b);
    else groups.set(b.sessionId, [b]);
  }
  // Records are newest first, so remount oldest first and leave the newest state mounted.
  return [...groups.values()].map((group) => group.reverse());
}

/**
 * The agent started anew (the machine woke and its agent was installed again, or it crashed): every folder it
 * showed is a mount with nothing behind it now, where `ls` waits half a minute and fails, and the chat's harness,
 * started there, never answers. Each is shown again where it was, with what the agent wrote in it. A folder whose
 * chat folder is gone is left alone; one that cannot be shown again says so in the log and the others still are.
 */
export async function showAgain(api: MachineApi, project: (b: MachineFolderProjectRequest) => Promise<unknown> = (b) => projectFolder(b, api, undefined, { again: true }), log: (line: string) => void = console.error): Promise<number> {
  const results = await Promise.all(
    projectionRecordGroups(api.home).map(async (records) => {
      let shown = 0;
      for (const b of records) {
        if (mounted.has(b.id)) continue;
        if (!existsSync(join(api.chatsDir, "folders", safe(b.sessionId)))) continue;
        try {
          await project(b);
          shown++;
        } catch (e) {
          log(`projection ${b.id}: not shown again: ${(e as Error).message}`);
        }
      }
      return shown;
    }),
  );
  return results.reduce((shown, result) => shown + result, 0);
}

type ProjectionRemounts = {
  ready(sessionId: string): Promise<void>;
};

/** Starts recorded remounts and exposes only the promise needed by each owning session. */
export function startProjectionRemounts(
  api: MachineApi,
  project: (b: MachineFolderProjectRequest) => Promise<unknown> = (b) => projectFolder(b, api, undefined, { again: true }),
): ProjectionRemounts {
  const pending = new Map<string, Promise<void>>();
  const finish = new Map<string, () => void>();
  for (const records of projectionRecordGroups(api.home)) {
    const eligible = records.filter((b) => !mounted.has(b.id) && existsSync(join(api.chatsDir, "folders", safe(b.sessionId))));
    if (eligible.length === 0) continue;
    let resolve!: () => void;
    let remaining = eligible.length;
    const sessionId = eligible[0]!.sessionId;
    pending.set(
      sessionId,
      new Promise<void>((done) => {
        resolve = done;
      }),
    );
    finish.set(sessionId, () => {
      remaining--;
      if (remaining === 0) {
        resolve();
        finish.delete(sessionId);
      }
    });
  }
  void showAgain(
    api,
    async (b) => {
      try {
        return await project(b);
      } finally {
        finish.get(b.sessionId)?.();
      }
    },
  )
    .catch(() => 0)
    .finally(() => {
      for (const resolve of finish.values()) resolve();
      finish.clear();
    });
  return {
    ready: (sessionId) => pending.get(sessionId) ?? Promise.resolve(),
  };
}

export async function unprojectAll() {
  for (const [id, m] of mounted) {
    stops.get(id)?.();
    stops.delete(id);
    await m.execRoot(["umount", "-l", m.dest]);
    await m.execRoot(["umount", "-l", m.lower]);
    m.server.stop();
    mounted.delete(id);
  }
}

/** What the projections did so far (for the machine's log and tests). */
export function projectionStats() {
  return [...mounted].map(([id, m]) => ({ id, transport: m.transport, ops: m.server.count.ops, ...m.tree.stats }));
}
