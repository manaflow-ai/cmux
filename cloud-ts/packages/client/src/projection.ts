import { spawnSync } from "node:child_process";
import { closeSync, constants, fstatSync, lstatSync, openSync, readSync, readdirSync, readlinkSync, realpathSync, type Stats } from "node:fs";
import { basename, join, resolve, sep } from "node:path";
import type { FromControl } from "@cloud-ts/protocol";
import type { FolderProjection, ProjectedEntry, ProjectionAsk, ProjectionErrorCode, ProjectionFetch, ProjectionListing } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_NS, PROJECTION_LIST_ENTRIES, PROJECTION_READ_BYTES } from "@cloud-ts/protocol/ext/folder";
import type { CloudClient, LiveSocket } from "./index.ts";

// This computer's half of a projected folder (protocol/src/ext/folder.ts): a folder too big to
// copy is served to its chat's machine as the machine reads it. Nothing is walked up front: a
// directory is listed when the machine first opens it, a file is read when the machine first
// reads it. Nothing is ever written here.
//
// What a machine may see is exactly what is inside the folder:
// - a path is plain names from the folder down (no empty part, ".", ".." or NUL), resolved
//   here, never by the machine;
// - the directory that holds the asked name must really be inside the folder (`realpath`), so
//   no link on the way leads out; a link itself is served as a link (its target text), never
//   followed, and a file is opened with O_NOFOLLOW;
// - only files, directories and links are listed (no sockets, devices or pipes), and files
//   whose names say they hold a credential are left out, as a copied folder leaves them here,
//   unless git tracks them (a copied folder brings those too, and `git status` stays clean).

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

/** Directories a listing does not run ahead into (they are listed when the machine opens them). */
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

const badPart = (p: string) => !p || p === "." || p === ".." || p.includes("\0") || p.includes("/");

/** One folder of this computer, as a machine may read it. */
/** How many levels above an asked directory a listing answer looks for more to bring along. */
const CLIMB = 4;

export class ProjectionSource {
  readonly root: string;
  readonly name: string;
  /** Counted for the log: listings, directories listed, reads, bytes read. */
  readonly stats = { lists: 0, dirs: 0, reads: 0, bytes: 0, refused: 0 };
  /** Credential-named files that were listed after all, by full path: git tracks them. */
  private readonly shown = new Set<string>();

  constructor(cwd: string) {
    this.root = realpathSync(resolve(cwd));
    if (!lstatSync(this.root).isDirectory()) throw new ProjectionError("ENOTDIR", `${cwd} is not a folder`);
    this.name = basename(resolve(cwd));
  }

  projection(): FolderProjection {
    const st = lstatSync(this.root);
    // A folder on a disk that takes `README` for `readme` (macOS's default): the machine looks names up the same way.
    let fold = false;
    try {
      const other = this.root === this.root.toUpperCase() ? this.root.toLowerCase() : this.root.toUpperCase();
      fold = other !== this.root && lstatSync(other).ino === st.ino;
    } catch {}
    return { v: 1, name: this.name, root: { n: "", t: "d", m: st.mode & 0o7777, s: 0, mt: Math.floor(st.mtimeMs) }, ...(fold ? { fold: true } : {}) };
  }

  /** The real path of `path` (from the folder), refusing anything that is not inside the folder. */
  private locate(path: string): { dir: string; name: string; full: string } {
    if (typeof path !== "string" || path.length > 16_384) throw new ProjectionError("ENOENT");
    if (path === "") return { dir: this.root, name: "", full: this.root };
    const parts = path.split("/");
    if (parts.some(badPart) || parts.slice(0, -1).some((p) => projectionHides(p))) {
      this.stats.refused++;
      throw new ProjectionError("ENOENT");
    }
    const name = parts.pop()!;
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

  /** Whether git tracks `name` in `dir` (asked only for the few names that look like credentials). */
  private tracked(dir: string, name: string): boolean {
    if (name.toLowerCase() === ".ds_store") return false;
    const r = spawnSync("git", ["-C", dir, "ls-files", "--error-unmatch", "--", name], { stdio: "ignore", timeout: 3000 });
    return r.status === 0;
  }

  private listOne(full: string): ProjectedEntry[] {
    let names: string[];
    try {
      names = readdirSync(full);
    } catch (e) {
      const code = (e as NodeJS.ErrnoException).code;
      throw new ProjectionError(code === "ENOENT" ? "ENOENT" : code === "ENOTDIR" ? "ENOTDIR" : code === "EACCES" || code === "EPERM" ? "EACCES" : "EIO");
    }
    const out: ProjectedEntry[] = [];
    for (const n of names) {
      if (n.includes("\0")) continue;
      try {
        const st = lstatSync(join(full, n));
        if (projectionHides(n)) {
          if (st.isDirectory() || !this.tracked(full, n)) continue;
          this.shown.add(join(full, n));
        }
        const e = entryOf(n, st, full);
        if (e) out.push(e);
      } catch {}
    }
    return out;
  }

  /**
   * Directories whose entries a listing answer already carried, each with the names of the
   * directories in it worth looking into: a later answer does not carry it again unasked, and
   * passes through it to the ones below without reading it again.
   */
  private readonly sent = new Map<string, string[]>();

  /**
   * `path`'s entries, then as many more directories as `budget` entries allow, nearest first:
   * the directories below it, then the ones beside it and below those, then beside its parent,
   * a few levels up. A walk of a tree (`find`, `git status`, a search) asks a few times, not
   * once per directory. A directory an earlier answer carried is not sent again unless it is
   * the one asked for; one that would pass the budget waits to be asked for.
   */
  async list(path: string, budget = PROJECTION_LIST_ENTRIES): Promise<ProjectionListing> {
    const at = this.locate(path);
    const st = lstatSync(at.full, { throwIfNoEntry: false });
    if (!st) throw new ProjectionError("ENOENT");
    if (!st.isDirectory()) throw new ProjectionError("ENOTDIR");
    this.stats.lists++;
    // The folder itself is what a machine asks first: one that asks again starts over (it restarted), knowing nothing.
    if (path === "") this.sent.clear();
    const dirs: Record<string, ProjectedEntry[]> = {};
    let count = 0;
    let sinceYield = 0;
    const full = (rel: string) => (rel ? join(this.root, ...rel.split("/")) : this.root);
    /** Breadth-first from `queue`; false once the budget is spent. */
    const sweep = async (queue: string[]): Promise<boolean> => {
      for (let i = 0; i < queue.length; i++) {
        const rel = queue[i]!;
        let kids = rel === path ? undefined : this.sent.get(rel);
        if (!kids) {
          let entries: ProjectedEntry[];
          try {
            entries = this.listOne(full(rel));
          } catch (e) {
            if (rel === path) throw e;
            continue; // a directory that cannot be read is listed (and fails) when the machine opens it
          }
          if (rel !== path && count + entries.length > budget) continue;
          dirs[rel] = entries;
          kids = entries.filter((e) => e.t === "d" && !HEAVY.has(e.n)).map((e) => e.n);
          this.sent.set(rel, kids);
          count += entries.length;
          this.stats.dirs++;
          if (count >= budget) return false;
          // A big answer is thousands of stats: the bridge's other work (the chat's stream) gets a turn.
          if ((sinceYield += entries.length) > 1500) {
            sinceYield = 0;
            await new Promise((r) => setImmediate(r));
          }
        }
        for (const n of kids) queue.push(rel ? `${rel}/${n}` : n);
      }
      return true;
    };
    if (!(await sweep([path]))) return { dirs };
    // Room left: what is beside the asked directory, then beside its parent, a few levels up. Not up to
    // the folder itself: what is beside a whole checkout is another checkout, which nobody asked about.
    let up = path;
    for (let level = 0; level < CLIMB && up.includes("/"); level++) {
      up = up.slice(0, up.lastIndexOf("/"));
      const kids = this.sent.get(up);
      if (!kids) break; // the machine does not have it, so it could not place what is below it
      if (!(await sweep(kids.map((n) => `${up}/${n}`)))) break;
    }
    return { dirs };
  }

  /** Up to `len` bytes of the file at `off` (short at its end). */
  read(path: string, off: number, len: number): Uint8Array {
    if (!Number.isSafeInteger(off) || off < 0 || !Number.isSafeInteger(len) || len < 0) throw new ProjectionError("EIO");
    const at = this.locate(path);
    if (!at.name) throw new ProjectionError("EISDIR");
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
      return got === want ? buf : buf.subarray(0, got);
    } finally {
      closeSync(fd);
    }
  }

  async answer(ask: ProjectionFetch): Promise<{ json: ProjectionListing } | { bytes: Uint8Array }> {
    if (ask.op === "list") return { json: await this.list(ask.path) };
    if (ask.op === "read") return { bytes: this.read(ask.path, ask.off, ask.len) };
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
export function serveProjections(client: CloudClient, o: { log?: (line: string) => void; refreshMs?: number } = {}): ProjectionServer {
  const sources = new Map<string, ProjectionSource>();
  let socket: LiveSocket | null = null;
  let timer: ReturnType<typeof setInterval> | null = null;
  const said = new Map<string, string>();
  const register = () => {
    if (socket && sources.size) socket.send({ op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [...sources.keys()] } });
    // What each folder was asked for since the last line, for the log.
    for (const [id, src] of sources) {
      const line = `${src.stats.lists} listings (${src.stats.dirs} directories), ${src.stats.reads} reads (${src.stats.bytes} bytes), ${src.stats.refused} refused`;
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
      sources.set(id, src);
      start();
      register();
      return src;
    },
    announce: register,
    has: (id) => sources.has(id),
    ids: () => [...sources.keys()],
    stop() {
      if (timer) clearInterval(timer);
      socket?.close();
      socket = null;
      sources.clear();
    },
  };
}
