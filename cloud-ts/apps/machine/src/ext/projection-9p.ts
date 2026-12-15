import { rmSync } from "node:fs";

// A read-only 9P2000.L file server, just what the Linux kernel's 9p client asks of one when
// it mounts a tree with `cache=loose,ro`. It serves a tree of nodes it is handed (projection.ts:
// a folder of the person's computer, listed and read as the agent goes); the kernel mounts it
// over a unix socket and an overlay puts the machine's own writable folder on top.
//
// Why 9p and not FUSE or NFS: the kernel client is built into the machine's kernel, speaks to a
// plain socket (no /dev/fuse handshake, no helper binary, no package in the image), keeps what
// it was told in its own caches (with `cache=loose` a name or a stat is asked once), and the
// protocol a read-only tree needs is the dozen messages below.
//
// Every message is `size[4] type[1] tag[2] body`, little-endian; a string is `len[2] bytes`;
// a qid is `type[1] version[4] path[8]`.

export type P9Node = {
  /** Unique and stable for the life of the tree (the qid path, and the inode number the kernel shows). */
  ino: number;
  t: "f" | "d" | "l";
  /** Permission bits. */
  mode: number;
  size: number;
  /** Modified: whole seconds and the nanoseconds past them. */
  mtime: number;
  mtimeNs: number;
  /** A link's target. */
  link?: string;
  name: string;
  parent: P9Node | null;
  /** Counts what the tree learned changed in or of this node; part of what the kernel compares to know its copy is old. */
  rev?: number;
  /** No longer in the tree (deleted or renamed on the person's computer): a handle to it is stale. */
  gone?: boolean;
};

export type P9Tree = {
  root: P9Node;
  /** A directory's entries by name; may ask elsewhere the first time. Rejects with a P9Error. */
  children(dir: P9Node): Promise<Map<string, P9Node>>;
  /** Up to `len` bytes at `off` (short only at the end of the file). Rejects with a P9Error. */
  read(file: P9Node, off: number, len: number): Promise<Uint8Array>;
  /** A name the listing does not have as spelled, found another way (a disk that ignores case). */
  fold?(dir: P9Node, name: string): P9Node | undefined;
  /** The kernel was told of `node` by name: it may hold on to it from now on. */
  known?(node: P9Node): void;
  /** A directory was opened to be read from its start (a walk's step). */
  opened?(dir: P9Node): void;
  /** Before a call is answered: learn what changed where the tree comes from, if it was not asked lately. Never rejects. */
  fresh?(): Promise<void> | undefined;
  /** Bring `node` up to date before it is answered about; false when it is no longer in the tree. Never rejects. */
  current?(node: P9Node): Promise<boolean> | boolean;
};

export const ERRNO = { EPERM: 1, ENOENT: 2, EIO: 5, EBADF: 9, EACCES: 13, ENOTDIR: 20, EISDIR: 21, EINVAL: 22, EROFS: 30, EOPNOTSUPP: 95 } as const;

export class P9Error extends Error {
  constructor(readonly errno: number) {
    super(`errno ${errno}`);
  }
}

const T = {
  statfs: 8, lopen: 12, lcreate: 14, symlink: 16, mknod: 18, rename: 20, readlink: 22, getattr: 24, setattr: 26, xattrwalk: 30,
  xattrcreate: 32, readdir: 40, fsync: 50, lock: 52, getlock: 54, link: 70, mkdir: 72, renameat: 74, unlinkat: 76, version: 100,
  auth: 102, attach: 104, flush: 108, walk: 110, read: 116, write: 118, clunk: 120, remove: 122,
} as const; // prettier-ignore
const RLERROR = 7;
const WRITES = new Set<number>([T.lcreate, T.symlink, T.mknod, T.rename, T.setattr, T.xattrcreate, T.link, T.mkdir, T.renameat, T.unlinkat, T.write, T.remove]);
const MAX_MSIZE = 1024 * 1024;
const S_IFDIR = 0o040000;
const S_IFREG = 0o100000;
const S_IFLNK = 0o120000;

class Reader {
  private v: DataView;
  o = 0;
  constructor(private b: Uint8Array) {
    this.v = new DataView(b.buffer, b.byteOffset, b.byteLength);
  }
  u8() {
    return this.v.getUint8(this.o++);
  }
  u16() {
    const x = this.v.getUint16(this.o, true);
    this.o += 2;
    return x;
  }
  u32() {
    const x = this.v.getUint32(this.o, true);
    this.o += 4;
    return x;
  }
  u64() {
    const x = this.v.getBigUint64(this.o, true);
    this.o += 8;
    return Number(x);
  }
  str() {
    const n = this.u16();
    const s = Buffer.from(this.b.buffer, this.b.byteOffset + this.o, n).toString("utf8");
    this.o += n;
    return s;
  }
}

class Writer {
  private b: Buffer;
  private v: DataView;
  o = 7;
  constructor(type: number, tag: number, cap = 256) {
    this.b = Buffer.allocUnsafe(cap);
    this.v = new DataView(this.b.buffer, this.b.byteOffset, this.b.byteLength);
    this.b[4] = type;
    this.v.setUint16(5, tag, true);
  }
  private need(n: number) {
    if (this.o + n <= this.b.length) return;
    const nb = Buffer.allocUnsafe(Math.max(this.b.length * 2, this.o + n));
    this.b.copy(nb, 0, 0, this.o);
    this.b = nb;
    this.v = new DataView(nb.buffer, nb.byteOffset, nb.byteLength);
  }
  u8(x: number) {
    this.need(1);
    this.b[this.o++] = x;
    return this;
  }
  u16(x: number) {
    this.need(2);
    this.v.setUint16(this.o, x, true);
    this.o += 2;
    return this;
  }
  u32(x: number) {
    this.need(4);
    this.v.setUint32(this.o, x >>> 0, true);
    this.o += 4;
    return this;
  }
  u64(x: number) {
    this.need(8);
    // Two halves, not a BigInt: a stat writes twenty of these, and a walk of a big tree stats every file.
    const n = x > 0 ? Math.floor(x) : 0;
    this.v.setUint32(this.o, n >>> 0, true);
    this.v.setUint32(this.o + 4, Math.floor(n / 0x1_0000_0000) >>> 0, true);
    this.o += 8;
    return this;
  }
  str(s: string) {
    const d = Buffer.from(s, "utf8");
    this.u16(d.length);
    this.bytes(d);
    return this;
  }
  bytes(d: Uint8Array) {
    this.need(d.length);
    this.b.set(d, this.o);
    this.o += d.length;
    return this;
  }
  qid(n: P9Node) {
    return this.u8(n.t === "d" ? 0x80 : n.t === "l" ? 0x02 : 0).u32(0).u64(n.ino);
  }
  done(): Uint8Array {
    this.v.setUint32(0, this.o, true);
    return this.b.subarray(0, this.o);
  }
}

type Fid = { node: P9Node };

/** One mounted client (the kernel opens one connection per mount). */
class Conn {
  private fids = new Map<number, Fid>();
  private msize = 8192;
  /** Requests being answered, by tag. One the kernel flushed (its caller was interrupted) is never answered. */
  private running = new Map<number, { flushed: boolean }>();
  constructor(
    private readonly tree: P9Tree,
    private readonly ids: { uid: number; gid: number },
    private readonly send: (d: Uint8Array) => void,
    private readonly count: { ops: number; faults: number; fids: number },
  ) {}

  async handle(msg: Uint8Array) {
    const r = new Reader(msg);
    r.o = 4;
    const type = r.u8();
    const tag = r.u16();
    this.count.ops++;
    if (type === T.flush) {
      // After Rflush the kernel gives the old tag to another request: an answer to the old one
      // would then be an answer it never asked for, and it drops the whole connection on that
      // (every later call EIO). So the old request's answer is dropped here, before Rflush goes.
      const old = this.running.get(r.u16());
      if (old) old.flushed = true;
      return this.send(new Writer(type + 1, tag).done());
    }
    const job = { flushed: false };
    this.running.set(tag, job);
    let reply: Uint8Array;
    try {
      reply = await this.dispatch(type, tag, r);
    } catch (e) {
      const errno = e instanceof P9Error ? e.errno : e instanceof RangeError ? ERRNO.EINVAL : ERRNO.EIO;
      if (!(e instanceof P9Error)) this.count.faults++;
      reply = new Writer(RLERROR, tag).u32(errno).done();
    }
    if (this.running.get(tag) === job) this.running.delete(tag);
    if (!job.flushed) this.send(reply);
  }

  private fid(n: number): Fid {
    const f = this.fids.get(n);
    if (!f) throw new P9Error(ERRNO.EBADF);
    return f;
  }

  private async dispatch(type: number, tag: number, r: Reader): Promise<Uint8Array> {
    const w = (cap?: number) => new Writer(type + 1, tag, cap);
    if (WRITES.has(type)) throw new P9Error(ERRNO.EROFS);
    switch (type) {
      case T.version: {
        this.msize = Math.max(4096, Math.min(r.u32(), MAX_MSIZE));
        const v = r.str();
        this.fids.clear();
        return w().u32(this.msize).str(v.startsWith("9P2000.L") ? "9P2000.L" : "unknown").done();
      }
      case T.attach: {
        const fid = r.u32();
        this.fids.set(fid, { node: this.tree.root });
        return w().qid(this.tree.root).done();
      }
      case T.walk: {
        const from = this.fid(r.u32());
        const newfid = r.u32();
        const n = r.u16();
        let at = from.node;
        const qids: P9Node[] = [];
        for (let i = 0; i < n; i++) {
          const name = r.str();
          let next: P9Node | undefined;
          try {
            if (at.t !== "d") throw new P9Error(ERRNO.ENOTDIR);
            next = name === ".." ? (at.parent ?? at) : name === "." ? at : ((await this.tree.children(at)).get(name) ?? this.tree.fold?.(at, name));
            if (!next) throw new P9Error(ERRNO.ENOENT);
          } catch (e) {
            // The first name failing fails the walk; a later one answers the names that did resolve.
            if (i === 0) throw e;
            break;
          }
          at = next;
          this.tree.known?.(at);
          qids.push(at);
        }
        if (qids.length === n) {
          this.fids.set(newfid, { node: at });
          this.count.fids = this.fids.size;
        }
        const out = w(16 + 13 * qids.length).u16(qids.length);
        for (const q of qids) out.qid(q);
        return out.done();
      }
      case T.getattr: {
        const { node } = this.fid(r.u32());
        const ifmt = node.t === "d" ? S_IFDIR : node.t === "l" ? S_IFLNK : S_IFREG;
        const size = node.t === "d" ? 4096 : node.size;
        const out = w(180).u64(0x7ff).qid(node).u32(ifmt | (node.mode & 0o7777)).u32(this.ids.uid).u32(this.ids.gid);
        out.u64(node.t === "d" ? 2 : 1).u64(0).u64(size).u64(4096).u64(Math.ceil(size / 512));
        for (let i = 0; i < 3; i++) out.u64(node.mtime).u64(node.mtimeNs); // atime, mtime, ctime
        return out.u64(0).u64(0).u64(0).u64(0).done(); // btime, gen, data_version
      }
      case T.lopen: {
        const { node } = this.fid(r.u32());
        const flags = r.u32();
        // O_WRONLY, O_RDWR, O_CREAT, O_TRUNC, O_APPEND: nothing here is ever written.
        if (flags & 0o3 || flags & 0o100 || flags & 0o1000 || flags & 0o2000) throw new P9Error(ERRNO.EROFS);
        return w().qid(node).u32(0).done();
      }
      case T.read: {
        const { node } = this.fid(r.u32());
        const off = r.u64();
        const count = Math.min(r.u32(), this.msize - 24);
        if (node.t === "d") throw new P9Error(ERRNO.EISDIR);
        const data = node.t === "l" ? new Uint8Array(0) : await this.tree.read(node, off, count);
        return w(16 + data.length).u32(data.length).bytes(data).done();
      }
      case T.readdir: {
        const { node } = this.fid(r.u32());
        const off = r.u64();
        const count = Math.min(r.u32(), this.msize - 24);
        if (node.t !== "d") throw new P9Error(ERRNO.ENOTDIR);
        if (off === 0) this.tree.opened?.(node);
        const kids = await this.tree.children(node);
        const out = w(Math.min(count, 64 * 1024) + 16).u32(0);
        const start = out.o;
        let i = 0;
        const emit = (n: P9Node, name: string) => {
          const index = i++;
          if (index < off) return true;
          const len = 13 + 8 + 1 + 2 + Buffer.byteLength(name);
          if (out.o - start + len > count) return false;
          out.qid(n).u64(index + 1).u8(n.t === "d" ? 4 : n.t === "l" ? 10 : 8).str(name);
          return true;
        };
        if (emit(node, ".") && emit(node.parent ?? node, "..")) for (const [name, n] of kids) if (!emit(n, name)) break;
        const d = out.done();
        new DataView(d.buffer, d.byteOffset, d.byteLength).setUint32(7, d.length - start, true);
        return d;
      }
      case T.readlink: {
        const { node } = this.fid(r.u32());
        if (node.t !== "l") throw new P9Error(ERRNO.EINVAL);
        return w(8 + Buffer.byteLength(node.link ?? "")).str(node.link ?? "").done();
      }
      case T.statfs:
        this.fid(r.u32());
        return w(64).u32(0x01021997).u32(4096).u64(1 << 28).u64(0).u64(0).u64(1 << 24).u64(0).u64(0).u32(255).done();
      case T.clunk:
        this.fids.delete(r.u32());
        this.count.fids = this.fids.size;
        return w().done();
      case T.fsync:
        return w().done();
      case T.lock:
        return w().u8(0).done(); // granted: nothing else can lock a tree no one writes
      case T.getlock: {
        r.u32(); // fid
        r.u8(); // type
        const start = r.u64();
        const length = r.u64();
        const proc = r.u32();
        return w(64).u8(2).u64(start).u64(length).u32(proc).str(r.str()).done(); // F_UNLCK
      }
      default:
        // xattrs, auth and anything newer: this tree has none.
        throw new P9Error(ERRNO.EOPNOTSUPP);
    }
  }
}

/** `faults`: calls that failed for a reason of this server's own (a bug), not of the tree. `fids`: nodes the kernel holds on to now. */
export type P9Server = { path: string; count: { ops: number; faults: number; fids: number }; stop(): void };

/** Serve `tree` on a unix socket at `path`; files and directories are shown as owned by `ids`. */
export function serveP9(tree: P9Tree, path: string, ids: { uid: number; gid: number }): P9Server {
  rmSync(path, { force: true });
  const count = { ops: 0, faults: 0, fids: 0 };
  type State = { conn: Conn; inbox: Buffer; out: Uint8Array[]; };
  const flush = (socket: import("bun").Socket<State>) => {
    const st = socket.data;
    while (st.out.length) {
      const d = st.out[0]!;
      const n = socket.write(d);
      if (n < 0) return void (st.out = []); // closed
      if (n < d.length) return void (st.out[0] = d.subarray(n));
      st.out.shift();
    }
  };
  const listener = Bun.listen<State>({
    unix: path,
    socket: {
      open(socket) {
        const st: State = {
          inbox: Buffer.alloc(0),
          out: [],
          conn: new Conn(tree, ids, (d) => {
            // Each reply is copied: the writer's buffer is its own, but a slice may wait in `out`.
            st.out.push(d);
            flush(socket);
          }, count),
        };
        socket.data = st;
      },
      data(socket, chunk) {
        const st = socket.data;
        st.inbox = st.inbox.length ? Buffer.concat([st.inbox, chunk]) : Buffer.from(chunk);
        for (;;) {
          if (st.inbox.length < 7) break;
          const size = st.inbox.readUInt32LE(0);
          if (size < 7 || size > MAX_MSIZE + 64) return void socket.end();
          if (st.inbox.length < size) break;
          const msg = st.inbox.subarray(0, size);
          st.inbox = st.inbox.subarray(size);
          void st.conn.handle(new Uint8Array(msg));
        }
      },
      drain(socket) {
        flush(socket);
      },
      close() {},
      error() {},
    },
  });
  return {
    path,
    count,
    stop() {
      listener.stop(true);
      rmSync(path, { force: true });
    },
  };
}
