import { randomBytes } from "node:crypto";
import { ERRNO, P9Error, type P9Node, type P9Tree } from "./projection-9p.ts";

// A read-only NFSv4.0 file server, just what the Linux kernel's NFS client asks of one when it
// mounts a tree read-only. It serves the same tree of nodes the 9p server does (projection.ts)
// to a kernel that has no 9p and no FUSE: the standard machine image's kernel is built with the
// NFSv4 client and nothing else a process can stand behind (no CONFIG_NET_9P, no CONFIG_FUSE_FS,
// no NFSv3, no loadable modules). The kernel mounts it from 127.0.0.1 with the options in its
// mount call alone (`mount -i`: no mount.nfs helper, no rpcbind, no package), and an overlay
// puts the machine's own writable folder on top, as with 9p.
//
// Version 4.0, not 4.1: no sessions to keep, and the dozen operations below are all a read-only
// tree needs. Nothing is delegated, so the kernel never needs a way to call back.
//
// The wire: ONC RPC over TCP (RFC 5531), each message a record `last[1 bit] length[31 bits]`,
// big-endian XDR, every item padded to four bytes. Program 100003 version 4 has two procedures:
// NULL and COMPOUND, a list of operations run in order until one fails (RFC 7530).

const PROGRAM = 100003;
const MAX_READ = 1024 * 1024;
const MAX_RECORD = 2 * 1024 * 1024;
/** How long the kernel may go without a word before it must say it is still there, in seconds. */
const LEASE_S = 3600;

const NFS = {
  OK: 0, PERM: 1, NOENT: 2, IO: 5, ACCESS: 13, NOTDIR: 20, ISDIR: 21, INVAL: 22, ROFS: 30, STALE: 70, BADHANDLE: 10001, NOTSUPP: 10004,
  TOOSMALL: 10005, NOFILEHANDLE: 10020, MINOR_VERS_MISMATCH: 10021, STALE_CLIENTID: 10022, BAD_STATEID: 10025, SYMLINK: 10029,
  RESTOREFH: 10030, BADXDR: 10036, OP_ILLEGAL: 10044,
} as const; // prettier-ignore

const OP = {
  access: 3, close: 4, commit: 5, create: 6, delegpurge: 7, delegreturn: 8, getattr: 9, getfh: 10, link: 11, lock: 12, lockt: 13,
  locku: 14, lookup: 15, lookupp: 16, nverify: 17, open: 18, openattr: 19, openConfirm: 20, openDowngrade: 21, putfh: 22, putpubfh: 23,
  putrootfh: 24, read: 25, readdir: 26, readlink: 27, remove: 28, rename: 29, renew: 30, restorefh: 31, savefh: 32, secinfo: 33,
  setattr: 34, setclientid: 35, setclientidConfirm: 36, verify: 37, write: 38, releaseLockowner: 39,
} as const; // prettier-ignore
const WRITES = new Set<number>([OP.commit, OP.create, OP.link, OP.openattr, OP.remove, OP.rename, OP.setattr, OP.write]);

class NfsError extends Error {
  constructor(readonly status: number) {
    super(`nfsstat ${status}`);
  }
}

/** The tree's errno as the kernel's NFS client hears it. */
const statusOf = (e: unknown): number => {
  if (e instanceof NfsError) return e.status;
  if (e instanceof RangeError) return NFS.BADXDR;
  if (!(e instanceof P9Error)) return NFS.IO;
  switch (e.errno) {
    case ERRNO.EPERM: return NFS.PERM;
    case ERRNO.ENOENT: return NFS.NOENT;
    case ERRNO.EACCES: return NFS.ACCESS;
    case ERRNO.ENOTDIR: return NFS.NOTDIR;
    case ERRNO.EISDIR: return NFS.ISDIR;
    case ERRNO.EINVAL: return NFS.INVAL;
    case ERRNO.EROFS: return NFS.ROFS;
    case ERRNO.EBADF: return NFS.BADHANDLE;
    case ERRNO.EOPNOTSUPP: return NFS.NOTSUPP;
    default: return NFS.IO;
  } // prettier-ignore
};

class Reader {
  private v: DataView;
  o = 0;
  constructor(private b: Uint8Array) {
    this.v = new DataView(b.buffer, b.byteOffset, b.byteLength);
  }
  u32() {
    const x = this.v.getUint32(this.o);
    this.o += 4;
    return x;
  }
  u64() {
    const x = this.v.getUint32(this.o) * 0x1_0000_0000 + this.v.getUint32(this.o + 4);
    this.o += 8;
    return x;
  }
  /** `n` bytes as they are (no length before them), and the padding after. */
  fixed(n: number): Uint8Array {
    if (n < 0 || this.o + n > this.b.length) throw new RangeError("short message");
    const d = this.b.subarray(this.o, this.o + n);
    this.o += (n + 3) & ~3;
    return d;
  }
  opaque(): Uint8Array {
    return this.fixed(this.u32());
  }
  str() {
    return Buffer.from(this.opaque()).toString("utf8");
  }
  bitmap(): number[] {
    const n = this.u32();
    if (n > 8) throw new RangeError("bitmap too long");
    const words: number[] = [];
    for (let i = 0; i < n; i++) words.push(this.u32());
    return words;
  }
}

class Writer {
  private b: Buffer;
  private v: DataView;
  o = 0;
  constructor(cap = 512) {
    this.b = Buffer.allocUnsafe(cap);
    this.v = new DataView(this.b.buffer, this.b.byteOffset, this.b.byteLength);
  }
  private need(n: number) {
    if (this.o + n <= this.b.length) return;
    const nb = Buffer.allocUnsafe(Math.max(this.b.length * 2, this.o + n));
    this.b.copy(nb, 0, 0, this.o);
    this.b = nb;
    this.v = new DataView(nb.buffer, nb.byteOffset, nb.byteLength);
  }
  u32(x: number) {
    this.need(4);
    this.v.setUint32(this.o, x >>> 0);
    this.o += 4;
    return this;
  }
  /** Two halves, not a BigInt: a listing writes several of these for every name. */
  u64(x: number) {
    const n = x > 0 ? Math.floor(x) : 0;
    return this.u32(Math.floor(n / 0x1_0000_0000)).u32(n);
  }
  /** Writes over what is at `at` (a count or a status known only once what follows it is written). */
  put(at: number, x: number) {
    this.v.setUint32(at, x >>> 0);
  }
  fixed(d: Uint8Array) {
    const padded = (d.length + 3) & ~3;
    this.need(padded);
    this.b.set(d, this.o);
    this.b.fill(0, this.o + d.length, this.o + padded);
    this.o += padded;
    return this;
  }
  opaque(d: Uint8Array) {
    return this.u32(d.length).fixed(d);
  }
  str(s: string) {
    return this.opaque(Buffer.from(s, "utf8"));
  }
  done(): Uint8Array {
    return this.b.subarray(0, this.o);
  }
}

const bits = (...at: number[]) => at.reduce((m, i) => (m | (1 << i)) >>> 0, 0);
/** The attributes this server answers (RFC 7530 section 5), by number: the first word holds 0-31, the second 32-63. */
const A = {
  supported: 0, type: 1, fhExpire: 2, change: 3, size: 4, linkSupport: 5, symlinkSupport: 6, namedAttr: 7, fsid: 8, uniqueHandles: 9,
  leaseTime: 10, rdattrError: 11, aclSupport: 13, cansettime: 15, caseInsensitive: 16, casePreserving: 17, chownRestricted: 18,
  filehandle: 19, fileid: 20, filesAvail: 21, filesFree: 22, filesTotal: 23, homogeneous: 26, maxFileSize: 27, maxLink: 28, maxName: 29,
  maxRead: 30, maxWrite: 31, mode: 33, noTrunc: 34, numlinks: 35, owner: 36, group: 37, rawdev: 41, spaceAvail: 42, spaceFree: 43,
  spaceTotal: 44, spaceUsed: 45, timeAccess: 47, timeDelta: 51, timeMetadata: 52, timeModify: 53, mountedOnFileid: 55,
} as const; // prettier-ignore
const SUP0 = bits(...Object.values(A).filter((i) => i < 32));
const SUP1 = bits(...Object.values(A).filter((i) => i >= 32).map((i) => i - 32));

type Open = { other: Uint8Array; seqid: number; node: P9Node; key: string };
const hex = (d: Uint8Array) => Buffer.from(d).toString("hex");

/** `fids`: files the kernel has open now. */
export type Nfs4Server = { port: number; count: { ops: number; faults: number; fids: number }; stop(): void };

class Nfs4 {
  /** New with each server: a handle or a client id of another one (an agent that restarted, another folder's server) is refused, never taken for one of this one's. */
  private readonly boot = randomBytes(4);
  private readonly fsid = randomBytes(4).readUInt32BE(0);
  /**
   * The nodes the kernel was handed, by inode number. Held weakly: the kernel never says it let go of
   * one, and the tree forgets the directories read longest ago (projection.ts). A handle to a node that
   * is gone is stale, and the kernel looks the name up again.
   */
  private readonly nodes = new Map<number, WeakRef<P9Node>>();
  private readonly gone = new FinalizationRegistry<number>((ino) => {
    if (this.nodes.get(ino)?.deref() === undefined) this.nodes.delete(ino);
  });
  private readonly clients = new Set<number>();
  private nextClient = 1;
  /** Files open now, by who opened which (the kernel opens a file once per owner, and counts on the same state coming back). */
  private readonly opens = new Map<string, Open>();
  private readonly byOther = new Map<string, Open>();
  /** Indexed view of large directory listings so paginated READDIR is O(1) per page instead of O(N^2). */
  private readonly dirLists = new WeakMap<Map<string, P9Node>, [string, P9Node][]>();
  private nextOpen = 1;
  private readonly owner: Uint8Array;
  private readonly group: Uint8Array;

  constructor(
    private readonly tree: P9Tree,
    ids: { uid: number; gid: number },
    readonly count: { ops: number; faults: number; fids: number },
  ) {
    // Numbers as text: the kernel's client takes an owner that is all digits as the id itself.
    this.owner = Buffer.from(String(ids.uid));
    this.group = Buffer.from(String(ids.gid));
  }

  private handle(n: P9Node): Uint8Array {
    if (n !== this.tree.root && !this.nodes.has(n.ino)) {
      this.nodes.set(n.ino, new WeakRef(n));
      this.gone.register(n, n.ino);
    }
    const fh = Buffer.allocUnsafe(12);
    fh.set(this.boot, 0);
    fh.writeUInt32BE(Math.floor(n.ino / 0x1_0000_0000), 4);
    fh.writeUInt32BE(n.ino >>> 0, 8);
    return fh;
  }

  private nodeOf(fh: Uint8Array): P9Node {
    if (fh.length !== 12) throw new NfsError(NFS.BADHANDLE);
    const b = Buffer.from(fh.buffer, fh.byteOffset, 12);
    if (!b.subarray(0, 4).equals(this.boot)) throw new NfsError(NFS.STALE);
    const ino = b.readUInt32BE(4) * 0x1_0000_0000 + b.readUInt32BE(8);
    const n = ino === this.tree.root.ino ? this.tree.root : this.nodes.get(ino)?.deref();
    if (!n || n.gone) throw new NfsError(NFS.STALE);
    return n;
  }

  /** A name in a directory, as the 9p server finds it. */
  private async find(dir: P9Node, name: string): Promise<P9Node | undefined> {
    if (dir.t !== "d") throw new NfsError(NFS.NOTDIR);
    const n = (await this.tree.children(dir)).get(name) ?? this.tree.fold?.(dir, name);
    if (n) this.tree.known?.(n);
    return n;
  }

  /**
   * What the kernel compares to know whether its copy of a file's bytes, or of a directory's names, is old: the
   * modified time, and the count of changes the tree learned of (an edit that keeps the time, a name in a directory
   * whose own time this machine has not read again).
   */
  private change(w: Writer, n: P9Node) {
    w.u32(n.mtime).u32((n.mtimeNs + (n.rev ?? 0) * 1_000_003) >>> 0);
  }

  /** The attributes asked for that this server has, in the order of their numbers: a bitmap, then their values as one opaque. */
  private fattr(w: Writer, req: number[], n: P9Node) {
    const b0 = ((req[0] ?? 0) & SUP0) >>> 0;
    const b1 = ((req[1] ?? 0) & SUP1) >>> 0;
    w.u32(2).u32(b0).u32(b1);
    const lenAt = w.o;
    w.u32(0);
    if (b0) {
      const has = (i: number) => (b0 >>> i) & 1;
      if (has(A.supported)) w.u32(2).u32(SUP0).u32(SUP1);
      if (has(A.type)) w.u32(n.t === "d" ? 2 : n.t === "l" ? 5 : 1);
      if (has(A.fhExpire)) w.u32(0);
      // Changes when the file does on the person's computer (as far as this machine was told).
      if (has(A.change)) this.change(w, n);
      if (has(A.size)) w.u64(n.t === "d" ? 4096 : n.t === "l" ? Buffer.byteLength(n.link ?? "") : n.size);
      if (has(A.linkSupport)) w.u32(0);
      if (has(A.symlinkSupport)) w.u32(1);
      if (has(A.namedAttr)) w.u32(0);
      if (has(A.fsid)) w.u64(this.fsid).u64(1);
      if (has(A.uniqueHandles)) w.u32(1);
      if (has(A.leaseTime)) w.u32(LEASE_S);
      if (has(A.rdattrError)) w.u32(0);
      if (has(A.aclSupport)) w.u32(0);
      if (has(A.cansettime)) w.u32(0);
      if (has(A.caseInsensitive)) w.u32(0);
      if (has(A.casePreserving)) w.u32(1);
      if (has(A.chownRestricted)) w.u32(1);
      if (has(A.filehandle)) {
        if (n.t === "d") this.tree.known?.(n);
        w.opaque(this.handle(n));
      }
      if (has(A.fileid)) w.u64(n.ino);
      if (has(A.filesAvail)) w.u64(0);
      if (has(A.filesFree)) w.u64(0);
      if (has(A.filesTotal)) w.u64(1 << 24);
      if (has(A.homogeneous)) w.u32(1);
      if (has(A.maxFileSize)) w.u32(0x7fffffff).u32(0xffffffff);
      if (has(A.maxLink)) w.u32(255);
      if (has(A.maxName)) w.u32(255);
      if (has(A.maxRead)) w.u64(MAX_READ);
      if (has(A.maxWrite)) w.u64(MAX_READ);
    }
    if (b1) {
      const has = (i: number) => (b1 >>> (i - 32)) & 1;
      const size = n.t === "d" ? 4096 : n.size;
      if (has(A.mode)) w.u32(n.mode & 0o7777);
      if (has(A.noTrunc)) w.u32(1);
      // Report 1 for directories (POSIX/Linux convention for filesystems without exact subdir counts, like overlayfs/btrfs)
      // so GNU `find` uses `d_type` cleanly without hard-link-count warnings or falling back to extra stats.
      if (has(A.numlinks)) w.u32(1);
      if (has(A.owner)) w.opaque(this.owner);
      if (has(A.group)) w.opaque(this.group);
      if (has(A.rawdev)) w.u32(0).u32(0);
      if (has(A.spaceAvail)) w.u64(0);
      if (has(A.spaceFree)) w.u64(0);
      if (has(A.spaceTotal)) w.u64(2 ** 40);
      if (has(A.spaceUsed)) w.u64(Math.ceil(size / 512) * 512);
      if (has(A.timeAccess)) w.u64(n.mtime).u32(n.mtimeNs);
      if (has(A.timeDelta)) w.u64(0).u32(1);
      if (has(A.timeMetadata)) w.u64(n.mtime).u32(n.mtimeNs);
      if (has(A.timeModify)) w.u64(n.mtime).u32(n.mtimeNs);
      if (has(A.mountedOnFileid)) w.u64(n.ino);
    }
    w.put(lenAt, w.o - lenAt - 4);
  }

  /** One COMPOUND: its operations in order, stopping at the first that fails. */
  async compound(r: Reader, w: Writer) {
    const tag = r.opaque();
    const minor = r.u32();
    const n = r.u32();
    const statusAt = w.o;
    w.u32(NFS.OK).opaque(tag);
    const countAt = w.o;
    w.u32(0);
    if (minor !== 0) return w.put(statusAt, NFS.MINOR_VERS_MISMATCH);
    // Asked of the person's computer at most every second or so, and only while the kernel is asking.
    await this.tree.fresh?.();
    const at: { cur?: P9Node; saved?: P9Node } = {};
    for (let i = 0; i < n; i++) {
      let op = 0;
      let status: number = NFS.OK;
      const opAt = w.o;
      try {
        op = r.u32();
        w.u32(op).u32(NFS.OK);
        this.count.ops++;
        await this.run(op, r, w, at);
      } catch (e) {
        status = statusOf(e);
        if (status === NFS.IO && !(e instanceof P9Error) && !(e instanceof NfsError)) this.count.faults++;
        // What the operation had written of its answer goes: a failed one answers its status alone.
        w.o = opAt;
        w.u32(status === NFS.OP_ILLEGAL ? 10044 : op).u32(status);
        if (op === OP.setattr) w.u32(0);
      }
      w.put(countAt, i + 1);
      if (status !== NFS.OK) {
        w.put(statusAt, status);
        break;
      }
    }
  }

  private cur(at: { cur?: P9Node }): P9Node {
    if (!at.cur) throw new NfsError(NFS.NOFILEHANDLE);
    return at.cur;
  }

  private async run(op: number, r: Reader, w: Writer, at: { cur?: P9Node; saved?: P9Node }): Promise<void> {
    if (WRITES.has(op)) throw new NfsError(NFS.ROFS);
    switch (op) {
      case OP.putrootfh:
        at.cur = this.tree.root;
        return;
      case OP.putfh: {
        const n = this.nodeOf(r.opaque());
        // What changed on the person's computer around it is read first: the answer is about the file as it is now.
        if (this.tree.current && !(await this.tree.current(n))) throw new NfsError(NFS.STALE);
        at.cur = n;
        return;
      }
      case OP.getfh:
        w.opaque(this.handle(this.cur(at)));
        return;
      case OP.savefh:
        at.saved = this.cur(at);
        return;
      case OP.restorefh:
        if (!at.saved) throw new NfsError(NFS.RESTOREFH);
        at.cur = at.saved;
        return;
      case OP.lookup: {
        const dir = this.cur(at);
        if (dir.t === "l") throw new NfsError(NFS.SYMLINK);
        const n = await this.find(dir, r.str());
        if (!n) throw new NfsError(NFS.NOENT);
        at.cur = n;
        return;
      }
      case OP.lookupp: {
        const dir = this.cur(at);
        if (dir.t !== "d") throw new NfsError(NFS.NOTDIR);
        if (!dir.parent) throw new NfsError(NFS.NOENT);
        at.cur = dir.parent;
        return;
      }
      case OP.getattr:
        this.fattr(w, r.bitmap(), this.cur(at));
        return;
      case OP.access: {
        const n = this.cur(at);
        const asked = r.u32() & 0x3f;
        // Read, look up and execute; never modify, extend or delete. Whether a file may be run is in its mode, which the kernel checks itself.
        w.u32(asked).u32(asked & (n.t === "d" ? 0x03 : 0x21));
        return;
      }
      case OP.readlink: {
        const n = this.cur(at);
        if (n.t !== "l") throw new NfsError(NFS.INVAL);
        w.str(n.link ?? "");
        return;
      }
      case OP.read: {
        const n = this.cur(at);
        r.fixed(16); // the stateid: nothing here is locked, so any reads
        const off = r.u64();
        const want = Math.min(r.u32(), MAX_READ);
        if (n.t === "d") throw new NfsError(NFS.ISDIR);
        if (n.t !== "f") throw new NfsError(NFS.INVAL);
        const data = await this.tree.read(n, off, want);
        w.u32(off + data.length >= n.size ? 1 : 0).opaque(data);
        return;
      }
      case OP.readdir:
        return this.readdir(r, w, this.cur(at));
      case OP.open:
        return this.open(r, w, at);
      case OP.openConfirm: {
        const stateid = r.fixed(16);
        r.u32();
        w.fixed(this.bump(stateid));
        return;
      }
      case OP.openDowngrade: {
        const stateid = r.fixed(16);
        r.u32();
        r.u32();
        r.u32();
        w.fixed(this.bump(stateid));
        return;
      }
      case OP.close: {
        r.u32();
        const stateid = r.fixed(16);
        const o = this.byOther.get(hex(stateid.subarray(4)));
        if (o) {
          this.byOther.delete(hex(o.other));
          this.opens.delete(o.key);
          this.count.fids = this.opens.size;
        }
        // Closing what is already closed (after this server started again) is no error: there is nothing left to close.
        w.fixed(stateid);
        return;
      }
      case OP.setclientid: {
        r.fixed(8);
        r.opaque();
        r.u32(); // where to call back: nothing is delegated, so nowhere
        r.opaque();
        r.opaque();
        r.u32();
        const id = this.nextClient++;
        this.clients.add(id);
        // The client id carries this server's own mark: the kernel takes two servers answering the same id for one server.
        w.fixed(this.boot).u32(id).fixed(this.boot).u32(id);
        return;
      }
      case OP.setclientidConfirm:
      case OP.renew: {
        const mark = r.fixed(4);
        const id = r.u32();
        if (op === OP.setclientidConfirm) r.fixed(8);
        if (!Buffer.from(mark).equals(this.boot) || !this.clients.has(id)) throw new NfsError(NFS.STALE_CLIENTID);
        return;
      }
      case OP.delegpurge:
      case OP.releaseLockowner:
        return;
      case OP.putpubfh:
      case OP.delegreturn:
      case OP.lock:
      case OP.lockt:
      case OP.locku:
      case OP.nverify:
      case OP.verify:
      case OP.secinfo:
        throw new NfsError(NFS.NOTSUPP);
      default:
        throw new NfsError(NFS.OP_ILLEGAL);
    }
  }

  /** The state of an open file again, one step on (the kernel counts the steps). */
  private bump(stateid: Uint8Array): Uint8Array {
    const o = this.byOther.get(hex(stateid.subarray(4)));
    if (!o) throw new NfsError(NFS.BAD_STATEID);
    return this.stateid(o, ++o.seqid);
  }

  private stateid(o: Open, seqid: number): Uint8Array {
    const s = Buffer.allocUnsafe(16);
    s.writeUInt32BE(seqid >>> 0, 0);
    s.set(o.other, 4);
    return s;
  }

  private async open(r: Reader, w: Writer, at: { cur?: P9Node }) {
    const dir = this.cur(at);
    r.u32(); // seqid
    const access = r.u32();
    r.u32(); // deny
    const owner = `${hex(r.fixed(8))}:${hex(r.opaque())}`;
    const creates = r.u32() === 1;
    if (creates) {
      if (r.u32() === 2) r.fixed(8);
      else {
        r.bitmap();
        r.opaque();
      }
    }
    const claim = r.u32();
    let n: P9Node | undefined;
    if (claim === 0) n = await this.find(dir, r.str());
    else if (claim === 1) {
      r.u32();
      n = dir; // what the kernel had open before this server started again, by its handle
    } else throw new NfsError(NFS.NOTSUPP);
    if (!n) throw new NfsError(creates ? NFS.ROFS : NFS.NOENT);
    if (n.t === "d") throw new NfsError(NFS.ISDIR);
    if (n.t === "l") throw new NfsError(NFS.SYMLINK);
    if (access & 2) throw new NfsError(NFS.ROFS);
    const key = `${owner}:${n.ino}`;
    let o = this.opens.get(key);
    if (!o) {
      const other = Buffer.alloc(12);
      other.set(this.boot, 0);
      other.writeUInt32BE(Math.floor(this.nextOpen / 0x1_0000_0000), 4);
      other.writeUInt32BE(this.nextOpen++ >>> 0, 8);
      o = { other, seqid: 0, node: n, key };
      this.opens.set(key, o);
      this.byOther.set(hex(other), o);
      this.count.fids = this.opens.size;
    }
    w.fixed(this.stateid(o, ++o.seqid));
    // Nothing changed in the directory: the same change before and after, read as one.
    w.u32(1);
    this.change(w, dir);
    this.change(w, dir);
    w.u32(4); // locks are POSIX; no confirm asked
    w.u32(0); // no attributes set
    w.u32(0); // nothing delegated
    at.cur = n;
  }

  private async readdir(r: Reader, w: Writer, dir: P9Node) {
    const cookie = r.u64();
    r.fixed(8);
    r.u32(); // dircount
    const max = Math.min(r.u32(), MAX_READ);
    const req = r.bitmap();
    if (dir.t !== "d") throw new NfsError(NFS.NOTDIR);
    if (cookie === 0) this.tree.opened?.(dir);
    const kids = await this.tree.children(dir);
    const start = w.o;
    w.u32(0).u32(0);
    // Cookies 0, 1 and 2 are the protocol's own: the entry at index i answers i + 3, and a read goes on after the one it names.
    const from = cookie === 0 ? 0 : cookie - 2;
    let wrote = 0;
    let eof = true;
    if (kids.size > 64) {
      let list = this.dirLists.get(kids);
      if (!list) {
        list = [...kids];
        this.dirLists.set(kids, list);
      }
      for (let index = from; index < list.length; index++) {
        const [name, n] = list[index]!;
        const mark = w.o;
        w.u32(1).u64(index + 3).str(name);
        this.fattr(w, req, n);
        // Room is kept for the end of the list and for what goes around this answer.
        if (w.o - start + 8 + 128 > max) {
          w.o = mark;
          if (!wrote) throw new NfsError(NFS.TOOSMALL);
          eof = false;
          break;
        }
        wrote++;
      }
    } else {
      let i = 0;
      for (const [name, n] of kids) {
        const index = i++;
        if (index < from) continue;
        const mark = w.o;
        w.u32(1).u64(index + 3).str(name);
        this.fattr(w, req, n);
        // Room is kept for the end of the list and for what goes around this answer.
        if (w.o - start + 8 + 128 > max) {
          w.o = mark;
          if (!wrote) throw new NfsError(NFS.TOOSMALL);
          eof = false;
          break;
        }
        wrote++;
      }
    }
    w.u32(0).u32(eof ? 1 : 0);
  }
}

/**
 * Serve `tree` to the kernel's NFSv4.0 client on a port of 127.0.0.1; files and directories are shown as
 * owned by `ids`. `anyPort`: also answer a caller that is not root (tests); otherwise only a connection
 * from a port below 1024 is answered, which only root can make and the kernel's mount does.
 */
export function serveNfs4(tree: P9Tree, ids: { uid: number; gid: number }, o: { anyPort?: boolean } = {}): Nfs4Server {
  const count = { ops: 0, faults: 0, fids: 0 };
  const nfs = new Nfs4(tree, ids, count);
  type State = { inbox: Buffer; record: Buffer[]; out: Uint8Array[] };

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

  /** One call: the reply with its record mark, or nothing for what is no call at all. */
  const call = async (msg: Uint8Array): Promise<Uint8Array | null> => {
    const r = new Reader(msg);
    const w = new Writer(1024);
    let xid = 0;
    try {
      xid = r.u32();
      if (r.u32() !== 0) return null; // a reply: this server calls no one
      const rpc = r.u32();
      const prog = r.u32();
      const vers = r.u32();
      const proc = r.u32();
      r.u32();
      r.opaque(); // who calls: every caller reads as the machine's user
      r.u32();
      r.opaque();
      w.u32(0).u32(xid).u32(1);
      if (rpc !== 2) w.u32(1).u32(0).u32(2).u32(2); // denied: RPC version 2 only
      else {
        w.u32(0).u32(0).u32(0); // accepted; no verifier
        if (prog !== PROGRAM) w.u32(1);
        else if (vers !== 4) w.u32(2).u32(4).u32(4);
        else if (proc === 0) w.u32(0);
        else if (proc === 1) {
          w.u32(0);
          await nfs.compound(r, w);
        } else w.u32(3);
      }
    } catch {
      // Not even a call's header: garbage.
      count.faults++;
      w.o = 0;
      w.u32(0).u32(xid).u32(1).u32(0).u32(0).u32(0).u32(4);
    }
    w.put(0, (0x80000000 | (w.o - 4)) >>> 0);
    return w.done();
  };

  const listener = Bun.listen<State>({
    hostname: "127.0.0.1",
    port: 0,
    socket: {
      open(socket) {
        socket.data = { inbox: Buffer.alloc(0), record: [], out: [] };
        const from = (socket as { remotePort?: number }).remotePort;
        if (!o.anyPort && typeof from === "number" && from >= 1024) socket.end();
      },
      data(socket, chunk) {
        const st = socket.data;
        st.inbox = st.inbox.length ? Buffer.concat([st.inbox, chunk]) : Buffer.from(chunk);
        for (;;) {
          if (st.inbox.length < 4) break;
          const mark = st.inbox.readUInt32BE(0);
          const size = mark & 0x7fffffff;
          if (size > MAX_RECORD) return void socket.end();
          if (st.inbox.length < 4 + size) break;
          st.record.push(st.inbox.subarray(4, 4 + size));
          st.inbox = st.inbox.subarray(4 + size);
          if (!(mark & 0x80000000)) continue; // more of this call follows
          const msg = st.record.length === 1 ? st.record[0]! : Buffer.concat(st.record);
          st.record = [];
          void call(new Uint8Array(msg)).then((reply) => {
            if (!reply) return;
            st.out.push(reply);
            flush(socket);
          });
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
    port: listener.port,
    count,
    stop() {
      listener.stop(true);
    },
  };
}
