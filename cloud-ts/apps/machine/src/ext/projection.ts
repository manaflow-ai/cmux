import { spawn } from "node:child_process";
import { closeSync, mkdirSync, openSync, readSync, writeSync } from "node:fs";
import { userInfo } from "node:os";
import { join } from "node:path";
import type { FolderProjection, MachineFolderProjectRequest, MachineFolderRestoreResponse, ProjectedEntry, ProjectionFetch, ProjectionListing } from "@cloud-ts/protocol/ext/folder";
import { PROJECTION_FETCH_MS, PROJECTION_READ_BYTES } from "@cloud-ts/protocol/ext/folder";
import { controlIdentity } from "../identity.ts";
import { ERRNO, P9Error, type P9Node, type P9Server, type P9Tree, serveP9 } from "./projection-9p.ts";
import type { MachineApi } from "./types.ts";

// The machine's half of a projected folder (protocol/src/ext/folder.ts): a folder of the
// person's computer too big to copy, shown here as it is there.
//
//   ~/chats/folders/<session>/<name>           the chat's cwd: a kernel overlay of
//     lower  ~/.cloud-ts/projection/<id>/lower   the folder, read-only: a 9p mount of the server below
//     upper  ~/.cloud-ts/projection/<id>/upper   everything the agent writes (never sent anywhere)
//
// The 9p server (projection-9p.ts) answers from `ProjectedTree`: a directory is asked of the
// person's computer the first time it is opened (the answer brings the directories below it
// too, so a walk costs a few questions), a file's bytes the first time they are read, in
// blocks kept in a sparse file on this machine's disk. The kernel keeps names, stats and pages
// it has seen (`cache=loose`), so most calls never reach this process a second time. While the
// computer is away, what was fetched still reads and the rest fails with EIO after
// `PROJECTION_FETCH_MS`, never a hang.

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

/** `blocks`: the pieces of the file this machine holds (in the cache file named by its ino). */
type Node = P9Node & { parent: Node | null; kids?: Map<string, Node>; lower?: Map<string, Node>; blocks?: Set<number>; readHere?: number; swept?: boolean; next?: number; ahead?: number };
export type Fetcher = (ask: ProjectionFetch) => Promise<Response>;

const errnoOf = (code: unknown) => (typeof code === "string" && code in ERRNO ? ERRNO[code as keyof typeof ERRNO] : ERRNO.EIO);

export class ProjectedTree implements P9Tree {
  readonly root: Node;
  private nextIno = 2;
  private listing = new Map<Node, Promise<Map<string, Node>>>();
  private fetching = new Map<string, Promise<void>>();
  private running = 0;
  private waiters: (() => void)[] = [];
  readonly stats = { lists: 0, reads: 0, bytes: 0, failed: 0, ahead: 0 };
  private readonly folds: boolean;

  constructor(
    p: FolderProjection,
    private readonly fetcher: Fetcher,
    /** Where fetched bytes are kept. */
    private readonly cacheDir: string,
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

  /** One question at a time per slot; the answer, or the errno the read ends with. */
  private async ask(a: ProjectionFetch): Promise<Response> {
    while (this.running >= PARALLEL) await new Promise<void>((r) => this.waiters.push(r));
    this.running++;
    try {
      let r: Response;
      try {
        r = await this.fetcher(a);
      } catch {
        throw new P9Error(ERRNO.EIO); // the link is down, or the answer never came
      }
      if (!r.ok) throw new P9Error(errnoOf(((await r.json().catch(() => null)) as { code?: string } | null)?.code));
      return r;
    } catch (e) {
      this.stats.failed++;
      throw e;
    } finally {
      this.running--;
      this.waiters.shift()?.();
    }
  }

  private adopt(dir: Node, entries: ProjectedEntry[]): Map<string, Node> {
    const kids = new Map<string, Node>();
    for (const e of entries) {
      if (!e || typeof e.n !== "string" || !e.n || e.n === "." || e.n === ".." || e.n.includes("/") || e.n.includes("\0")) continue;
      kids.set(e.n, this.node(e, dir));
    }
    dir.kids = kids;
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
    if (d.kids) return Promise.resolve(d.kids);
    let p = this.listing.get(d);
    if (!p) {
      const path = this.pathOf(d);
      p = (async () => {
        this.stats.lists++;
        const r = (await (await this.ask({ op: "list", path })).json()) as ProjectionListing;
        const own = r?.dirs?.[path];
        if (!Array.isArray(own)) throw new P9Error(ERRNO.EIO);
        const kids = this.adopt(d, own);
        // Directories near it came along (below it, beside it, further up), each after its parent.
        for (const [rel, entries] of Object.entries(r.dirs)) {
          if (rel === path || !rel || !Array.isArray(entries)) continue;
          let at: Node | undefined = this.root;
          for (const name of rel.split("/")) at = at?.kids?.get(name);
          if (at && at.t === "d" && !at.kids && !this.listing.has(at)) this.adopt(at, entries);
          else if (!at && this.early.size < EARLY_MAX) this.early.set(rel, entries);
        }
        return kids;
      })();
      this.listing.set(d, p);
      p.finally(() => this.listing.delete(d)).catch(() => {});
    }
    return p;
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

  private block(n: Node, i: number): Promise<void> {
    return n.blocks?.has(i) ? Promise.resolve() : (this.fetching.get(`${n.ino}:${i}`) ?? this.run(n, i, 1));
  }

  /** Blocks `i`..`i + count - 1` in one question to the computer. */
  private run(n: Node, i: number, count: number): Promise<void> {
    const off = i * BLOCK;
    const len = Math.min(count * BLOCK, n.size - off);
    const p = (async () => {
      const data = new Uint8Array(await (await this.ask({ op: "read", path: this.pathOf(n), off, len })).arrayBuffer());
      // A file that got shorter on the computer since it was listed reads as zeros past its new end.
      this.withCache(n, (fd) => data.length && writeSync(fd, data, 0, Math.min(data.length, len), off));
      for (let k = 0; k < count; k++) n.blocks!.add(i + k);
      this.stats.reads++;
      this.stats.bytes += data.length;
    })();
    for (let k = 0; k < count; k++) {
      const key = `${n.ino}:${i + k}`;
      this.fetching.set(key, p);
      p.finally(() => this.fetching.get(key) === p && this.fetching.delete(key)).catch(() => {});
    }
    return p;
  }

  /** Blocks `from`..`to` that are neither here nor on their way, asked for in as few questions as `RUN` allows. */
  private want(n: Node, from: number, to: number): void {
    for (let i = from; i <= to; ) {
      if (n.blocks?.has(i) || this.fetching.has(`${n.ino}:${i}`)) {
        i++;
        continue;
      }
      let count = 1;
      while (count < RUN && i + count <= to && !n.blocks?.has(i + count) && !this.fetching.has(`${n.ino}:${i + count}`)) count++;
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
    for (const k of dir.kids.values()) {
      if (k === n || k.t !== "f" || k.blocks || !k.size || k.size > AHEAD_FILE_BYTES || (budget -= k.size) < 0) continue;
      this.stats.ahead++;
      this.block(k, 0).catch(() => {});
    }
  }

  async read(file: P9Node, off: number, len: number): Promise<Uint8Array> {
    const n = file as Node;
    const end = Math.min(n.size, off + len);
    if (off >= end) return new Uint8Array(0);
    this.sweep(n);
    const first = Math.floor(off / BLOCK);
    const last = Math.floor((end - 1) / BLOCK);
    this.want(n, first, last);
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

}

function run(cmd: string[]): Promise<{ code: number; out: string }> {
  return new Promise((resolve) => {
    const p = spawn(cmd[0]!, cmd.slice(1), { stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (out += d));
    p.on("error", (e) => resolve({ code: 127, out: e.message }));
    p.on("close", (code) => resolve({ code: code ?? 1, out }));
  });
}

/** As root: the machine user may `sudo` without a password; a machine agent that is root needs none. */
const root = (cmd: string[]) => run(process.getuid?.() === 0 ? cmd : ["sudo", "-n", ...cmd]);

const safe = (s: string) => s.replace(/[^A-Za-z0-9._ -]/g, "-").replace(/^[.\s]+/, "") || "folder";

/** Asks the control plane this machine is linked to, with its link token. */
export function controlFetcher(id: string): Fetcher {
  return (ask) => {
    const me = controlIdentity();
    const u = new URL(me.controlUrl);
    const url = `${u.protocol === "wss:" ? "https:" : "http:"}//${u.host}/v1/folders/machine/${encodeURIComponent(id)}/fetch?machine=${encodeURIComponent(me.machineId)}&token=${encodeURIComponent(me.token)}`;
    return fetch(url, { method: "POST", body: JSON.stringify(ask), signal: AbortSignal.timeout(PROJECTION_FETCH_MS + 5000) });
  };
}

type Mounted = { server: P9Server; tree: ProjectedTree; dest: string; lower: string };
const mounted = new Map<string, Mounted>();

/** Show the projected folder `b.id` as the session's folder; the path is the session's cwd. */
export async function projectFolder(b: MachineFolderProjectRequest, api: MachineApi, fetcher: Fetcher = controlFetcher(b.id)): Promise<MachineFolderRestoreResponse> {
  const t0 = performance.now();
  if (process.platform !== "linux") throw new Error("a folder this big is shown from the person's computer as it is read, which needs a Linux machine");
  const id = safe(b.id);
  const base = join(api.home, ".cloud-ts", "projection", id);
  const [lower, upper, work, cache] = ["lower", "upper", "work", "cache"].map((d) => join(base, d)) as [string, string, string, string];
  const dest = join(api.chatsDir, "folders", safe(b.sessionId), safe(b.projection.name));
  for (const d of [lower, upper, work, cache, dest]) mkdirSync(d, { recursive: true });
  const me = userInfo();
  const tree = new ProjectedTree(b.projection, fetcher, cache);
  const sock = join(base, "9p.sock");
  const server = serveP9(tree, sock, { uid: me.uid, gid: me.gid });
  const fail = async (what: string, out: string): Promise<never> => {
    await root(["umount", "-l", lower]);
    server.stop();
    throw new Error(`${what} failed: ${out.trim().split("\n").slice(-2).join(" ") || "no output"}`);
  };
  // The folder itself is listed before anything is mounted: a computer that is not answering fails the start in words.
  await tree.children(tree.root).catch(() => fail("reading the folder from the person's computer", "the computer did not answer"));
  const m9 = await root(["mount", "-t", "9p", "-o", "trans=unix,version=9p2000.L,cache=loose,ro,access=any,msize=1048576", sock, lower]);
  if (m9.code !== 0) await fail("mounting the projected folder", m9.out);
  const ov = await root(["mount", "-t", "overlay", "overlay", "-o", `lowerdir=${lower},upperdir=${upper},workdir=${work}`, dest]);
  if (ov.code !== 0) await fail("mounting the chat's folder", ov.out);
  // A repository in the folder has an index written on the person's computer: its inode, device, owner and
  // change-time fields can never match here, and git would read every file's bytes to compare. With these two
  // settings it compares what does carry over (size and modified time), so `git status` reads no file.
  await root(["git", "config", "--system", "core.checkStat", "minimal"]);
  await root(["git", "config", "--system", "core.trustctime", "false"]);
  // A commit must not set off a repack: that reads every pack, gigabytes of them, through the person's computer.
  await root(["git", "config", "--system", "gc.auto", "0"]);
  await root(["git", "config", "--system", "maintenance.auto", "false"]);
  mounted.set(b.id, { server, tree, dest, lower });
  return { cwd: dest, ms: Math.round(performance.now() - t0) };
}

export async function unprojectAll() {
  for (const [id, m] of mounted) {
    await root(["umount", "-l", m.dest]);
    await root(["umount", "-l", m.lower]);
    m.server.stop();
    mounted.delete(id);
  }
}

/** What the projections did so far (for the machine's log and tests). */
export function projectionStats() {
  return [...mounted].map(([id, m]) => ({ id, ops: m.server.count.ops, ...m.tree.stats }));
}
