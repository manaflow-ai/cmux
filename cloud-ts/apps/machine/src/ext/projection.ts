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
const BLOCK = 1024 * 1024;
/** Questions to the person's computer in flight at once. */
const PARALLEL = 12;

/** `blocks`: the pieces of the file this machine holds (in the cache file named by its ino). */
type Node = P9Node & { parent: Node | null; kids?: Map<string, Node>; blocks?: Set<number> };
export type Fetcher = (ask: ProjectionFetch) => Promise<Response>;

const errnoOf = (code: unknown) => (typeof code === "string" && code in ERRNO ? ERRNO[code as keyof typeof ERRNO] : ERRNO.EIO);

export class ProjectedTree implements P9Tree {
  readonly root: Node;
  private nextIno = 2;
  private listing = new Map<Node, Promise<Map<string, Node>>>();
  private fetching = new Map<string, Promise<void>>();
  private running = 0;
  private waiters: (() => void)[] = [];
  readonly stats = { lists: 0, reads: 0, bytes: 0, failed: 0 };

  constructor(
    p: FolderProjection,
    private readonly fetcher: Fetcher,
    /** Where fetched bytes are kept. */
    private readonly cacheDir: string,
  ) {
    this.root = this.node(p.root, null);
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
    return kids;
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
        // The directories below came along: the nearest first, so each one's parent is already here.
        for (const [rel, entries] of Object.entries(r.dirs)) {
          if (rel === path || !Array.isArray(entries)) continue;
          const below = rel.slice(path ? path.length + 1 : 0).split("/");
          let at: Node | undefined = d;
          for (const name of below) at = at?.kids?.get(name);
          if (at && at.t === "d" && !at.kids && !this.listing.has(at)) this.adopt(at, entries);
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
    if (n.blocks?.has(i)) return Promise.resolve();
    const key = `${n.ino}:${i}`;
    let p = this.fetching.get(key);
    if (!p) {
      p = (async () => {
        const off = i * BLOCK;
        const len = Math.min(BLOCK, PROJECTION_READ_BYTES, n.size - off);
        const data = new Uint8Array(await (await this.ask({ op: "read", path: this.pathOf(n), off, len })).arrayBuffer());
        // A file that got shorter on the computer since it was listed reads as zeros past its new end.
        this.withCache(n, (fd) => data.length && writeSync(fd, data, 0, Math.min(data.length, len), off));
        n.blocks!.add(i);
        this.stats.reads++;
        this.stats.bytes += data.length;
      })();
      this.fetching.set(key, p);
      p.finally(() => this.fetching.delete(key)).catch(() => {});
    }
    return p;
  }

  async read(file: P9Node, off: number, len: number): Promise<Uint8Array> {
    const n = file as Node;
    const end = Math.min(n.size, off + len);
    if (off >= end) return new Uint8Array(0);
    const first = Math.floor(off / BLOCK);
    const last = Math.floor((end - 1) / BLOCK);
    const need: Promise<void>[] = [];
    for (let i = first; i <= last; i++) need.push(this.block(n, i));
    // A read near the start of a big file is usually the start of all of it: the next block comes along.
    if (last + 1 < Math.ceil(n.size / BLOCK)) this.block(n, last + 1).catch(() => {});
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
