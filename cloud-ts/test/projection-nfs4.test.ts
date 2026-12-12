import { afterAll, expect, test } from "bun:test";
import { connect } from "node:net";
import { ERRNO, P9Error, type P9Node, type P9Tree } from "../apps/machine/src/ext/projection-9p.ts";
import { type Nfs4Server, serveNfs4 } from "../apps/machine/src/ext/projection-nfs4.ts";
import { type Fetcher, lowerMount, ProjectedTree, projectionTransport, unpacked } from "../apps/machine/src/ext/projection.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { blobs } from "../packages/client/src/move.ts";
import { tmpdir } from "node:os";
import { join } from "node:path";

// The standard machine image's kernel mounts neither 9p nor FUSE: a projected folder is mounted there by
// the kernel's NFSv4 client from a file server in the machine agent. Here: which transport a kernel gets,
// and the NFSv4 server spoken to as the kernel does (RPC records over TCP, COMPOUND calls). The mount
// itself needs Linux and root: it is proven on a real machine.

test("the transport is the kernel's to say: NFSv4 where it has it, 9p where it has only that, neither is said", () => {
  const standardImage = "nodev\tsysfs\nnodev\ttmpfs\n\text4\n\tsquashfs\nnodev\tnfs\nnodev\tnfs4\nnodev\toverlay\n\txfs\n";
  expect(projectionTransport(standardImage, {})).toBe("nfs4");
  expect(projectionTransport(`${standardImage}nodev\t9p\n`, {})).toBe("nfs4");
  expect(projectionTransport("nodev\tsysfs\nnodev\t9p\n", {})).toBe("9p");
  expect(projectionTransport("nodev\tsysfs\n\text4\nnodev\toverlay\n", {})).toBe(null);
  // A name with 9p in it is not 9p.
  expect(projectionTransport("nodev\tv9pfs\n", {})).toBe(null);
  expect(projectionTransport(`${standardImage}nodev\t9p\n`, { CLOUD_TS_PROJECTION_TRANSPORT: "nfs4" })).toBe("nfs4");
  expect(projectionTransport(standardImage, { CLOUD_TS_PROJECTION_TRANSPORT: "fuse" })).toBe("nfs4");
});

test("the NFS mount needs no helper and never hangs on a file server that is gone", () => {
  const m = lowerMount("nfs4", { sock: "/x/9p.sock", port: 40123 }, "/x/lower");
  expect(m.slice(0, 5)).toEqual(["mount", "-i", "-t", "nfs4", "-o"]);
  const opts = m[5]!.split(",");
  for (const o of ["ro", "vers=4.0", "port=40123", "addr=127.0.0.1", "clientaddr=127.0.0.1", "soft"]) expect(opts).toContain(o);
  expect(opts).not.toContain("hard");
  expect(m.slice(6)).toEqual(["127.0.0.1:/", "/x/lower"]);
  const p9 = lowerMount("9p", { sock: "/x/9p.sock", port: 0 }, "/x/lower");
  expect(p9.slice(0, 3)).toEqual(["mount", "-t", "9p"]);
  expect(p9.slice(-2)).toEqual(["/x/9p.sock", "/x/lower"]);
});

test("an answer that came packed twice (the hosted edge packs a gzip body again) is read; one that came right is left alone", async () => {
  const listing = { dirs: { "": [{ n: "a.txt", t: "f", m: 0o644, s: 6, mt: 1 }] } };
  const once = Bun.gzipSync(Buffer.from(JSON.stringify(listing)));
  expect(JSON.parse(Buffer.from(unpacked(once)).toString())).toEqual(listing);
  expect(JSON.parse(Buffer.from(unpacked(Bun.gzipSync(once))).toString())).toEqual(listing);
  expect(Buffer.from(unpacked(Buffer.from(JSON.stringify(listing)))).toString()).toBe(JSON.stringify(listing));
  // Bytes that only begin like gzip are a file's own bytes.
  const looksPacked = new Uint8Array(64).fill(7);
  looksPacked.set([0x1f, 0x8b, 8]);
  expect(unpacked(looksPacked)).toBe(looksPacked);

  // Through the tree: a listing and a file's bytes, each packed once more than `fetch` undoes.
  const text = "x".repeat(10_000);
  const fetcher: Fetcher = async (a) => new Response(Bun.gzipSync(a.op === "list" ? Buffer.from(JSON.stringify({ dirs: { "": [{ n: "t.txt", t: "f", m: 0o644, s: text.length, mt: 1 }] } })) : Buffer.from(text)));
  const t = new ProjectedTree({ v: 1, name: "w", root: { n: "", t: "d", m: 0o755, s: 0, mt: 1 } }, fetcher, join(tmpdir(), `cloud-ts-nfs4-${process.pid}`));
  const file = (await t.children(t.root)).get("t.txt")!;
  expect(Buffer.from(await t.read(file, 0, text.length)).toString()).toBe(text);
  // And why a question failed is kept, for the start that fails on it.
  const down = new ProjectedTree({ v: 1, name: "w", root: { n: "", t: "d", m: 0o755, s: 0, mt: 1 } }, async () => Response.json({ error: "the person's computer is not connected", code: "EIO" }, { status: 503 }), join(tmpdir(), `cloud-ts-nfs4-${process.pid}`));
  await expect(down.children(down.root)).rejects.toMatchObject({ errno: ERRNO.EIO });
  expect(down.lastFailure).toBe("503: the person's computer is not connected");
});

test("a folder's chunks go up as every other call does: with the team and the build space beside the token", async () => {
  // Sent with the token alone, the hosted backend (which tells a dev build's account by its build space) answered 401 and no folder was copied.
  const seen: { method: string; path: string; auth: string | null; team: string | null; space: string | null; bytes: number }[] = [];
  const backend = Bun.serve({
    port: 0,
    async fetch(req) {
      const h = req.headers;
      seen.push({ method: req.method, path: new URL(req.url).pathname, auth: h.get("authorization"), team: h.get("x-cmux-team"), space: h.get("x-cmux-build-space"), bytes: (await req.arrayBuffer()).byteLength });
      if (h.get("x-cmux-build-space") !== "dev:x") return Response.json({ error: "no account" }, { status: 401 });
      return req.method === "GET" ? new Response(new Uint8Array([1, 2, 3])) : Response.json({ ok: true });
    },
  });
  try {
    const url = `http://127.0.0.1:${backend.port}`;
    const io = blobs(new CloudClient({ baseUrl: url, token: "tok", team: "team_1", space: "dev:x" }));
    await io.put("a".repeat(64), new Uint8Array(5));
    expect([...(await io.get("a".repeat(64)))]).toEqual([1, 2, 3]);
    for (const s of seen) expect(s).toMatchObject({ path: `/v1/move/blobs/${"a".repeat(64)}`, auth: "Bearer tok", team: "team_1", space: "dev:x" });
    expect(seen.map((s) => [s.method, s.bytes])).toEqual([["PUT", 5], ["GET", 0]]); // prettier-ignore
    // A refusal still says what failed and how.
    const other = blobs(new CloudClient({ baseUrl: url, token: "tok" }));
    await expect(other.put("b".repeat(64), new Uint8Array(1))).rejects.toThrow("chunk upload failed (401: no account)");
  } finally {
    backend.stop(true);
  }
});

// ---- a tree in memory, and the kernel's side of the wire ----

type N = P9Node & { kids?: Map<string, N>; data?: Uint8Array };
let ino = 1;
const mk = (name: string, t: "f" | "d" | "l", parent: N | null, x: Partial<N> = {}): N => {
  const n: N = { ino: ino++, t, mode: t === "d" ? 0o755 : 0o644, size: x.data?.length ?? 0, mtime: 1_700_000_000, mtimeNs: 5, name, parent, ...x };
  if (t === "d") n.kids = new Map();
  parent?.kids!.set(name, n);
  return n;
};
const rootNode = mk("", "d", null);
const big = new Uint8Array(300_000).map((_, i) => i % 251);
mk("a.txt", "f", rootNode, { data: new TextEncoder().encode("hello\n") });
mk("run.sh", "f", rootNode, { data: new TextEncoder().encode("#!/bin/sh\n"), mode: 0o755 });
mk("link", "l", rootNode, { link: "a.txt" });
const docs = mk("docs", "d", rootNode);
mk("big.bin", "f", docs, { data: big });
const many = mk("many", "d", rootNode);
for (let i = 0; i < 500; i++) mk(`file-${String(i).padStart(4, "0")}.txt`, "f", many, { data: new Uint8Array(1) });
const away = mk("away", "d", rootNode);

const calls = { children: 0, read: 0, opened: 0, known: 0 };
const tree: P9Tree = {
  root: rootNode,
  async children(d) {
    calls.children++;
    if (d === away) throw new P9Error(ERRNO.EIO); // the person's computer did not answer
    return (d as N).kids!;
  },
  async read(f, off, len) {
    calls.read++;
    return (f as N).data!.subarray(off, off + len);
  },
  fold: (d, name) => [...(d as N).kids!.values()].find((k) => k.name.toLowerCase() === name.toLowerCase()),
  known: () => void calls.known++,
  opened: () => void calls.opened++,
};

class X {
  parts: Buffer[] = [];
  u32(x: number) {
    const b = Buffer.alloc(4);
    b.writeUInt32BE(x >>> 0);
    this.parts.push(b);
    return this;
  }
  u64(x: number) {
    return this.u32(Math.floor(x / 2 ** 32)).u32(x);
  }
  fixed(d: Uint8Array) {
    this.parts.push(Buffer.from(d), Buffer.alloc((4 - (d.length % 4)) % 4));
    return this;
  }
  opaque(d: Uint8Array | string) {
    const b = typeof d === "string" ? Buffer.from(d) : d;
    return this.u32(b.length).fixed(b);
  }
  bitmap(...words: number[]) {
    this.u32(words.length);
    for (const w of words) this.u32(w);
    return this;
  }
  done() {
    return Buffer.concat(this.parts);
  }
}
class R {
  o = 0;
  constructor(readonly b: Buffer) {}
  u32() {
    const x = this.b.readUInt32BE(this.o);
    this.o += 4;
    return x;
  }
  u64() {
    return this.u32() * 2 ** 32 + this.u32();
  }
  fixed(n: number) {
    const d = this.b.subarray(this.o, this.o + n);
    this.o += (n + 3) & ~3;
    return d;
  }
  opaque() {
    return this.fixed(this.u32());
  }
}

/** One connection, as the kernel keeps one: calls go out with their own ids and answers come back in any order. */
class Client {
  private sock: ReturnType<typeof connect>;
  private inbox = Buffer.alloc(0);
  private waiting = new Map<number, (b: Buffer) => void>();
  private xid = 100;
  closed = false;
  constructor(port: number) {
    this.sock = connect(port, "127.0.0.1");
    this.sock.on("close", () => (this.closed = true));
    this.sock.on("data", (d) => {
      this.inbox = Buffer.concat([this.inbox, d as Buffer]);
      while (this.inbox.length >= 4) {
        const size = this.inbox.readUInt32BE(0) & 0x7fffffff;
        if (this.inbox.length < 4 + size) break;
        const msg = this.inbox.subarray(4, 4 + size);
        this.inbox = this.inbox.subarray(4 + size);
        this.waiting.get(msg.readUInt32BE(0))?.(msg);
      }
    });
  }
  /** `split`: send the call as two records' fragments, as a long one is. */
  rpc(proc: number, body: Buffer, o: { prog?: number; vers?: number; split?: boolean } = {}): Promise<R> {
    const xid = this.xid++;
    const msg = new X().u32(xid).u32(0).u32(2).u32(o.prog ?? 100003).u32(o.vers ?? 4).u32(proc).u32(1).opaque(new X().u32(0).opaque("m").u32(0).u32(0).u32(0).done()).u32(0).u32(0).fixed(body).done(); // prettier-ignore
    const mark = (n: number, last: boolean) => new X().u32(((last ? 0x80000000 : 0) | n) >>> 0).done();
    if (o.split) {
      this.sock.write(Buffer.concat([mark(8, false), msg.subarray(0, 8)]));
      this.sock.write(Buffer.concat([mark(msg.length - 8, true), msg.subarray(8)]));
    } else this.sock.write(Buffer.concat([mark(msg.length, true), msg]));
    return new Promise((resolve) => this.waiting.set(xid, (b) => resolve(new R(b))));
  }
  /** A COMPOUND of `ops` (each already encoded with its number): the reply past the RPC header, at the compound's status. */
  async compound(ops: Buffer[], o: { minor?: number; split?: boolean } = {}): Promise<{ status: number; n: number; r: R }> {
    const body = new X().opaque("t").u32(o.minor ?? 0).u32(ops.length);
    for (const op of ops) body.fixed(op);
    const r = await this.rpc(1, body.done(), o);
    expect([r.u32() >= 100, r.u32(), r.u32(), r.u32(), r.u32(), r.u32()]).toEqual([true, 1, 0, 0, 0, 0]); // xid, reply, accepted, no verifier, success
    const status = r.u32();
    expect(r.opaque().toString()).toBe("t");
    return { status, n: r.u32(), r };
  }
  close() {
    this.sock.destroy();
  }
}

const op = (n: number) => new X().u32(n);
const PUTROOTFH = op(24).done();
const GETFH = op(10).done();
const putfh = (fh: Uint8Array) => op(22).opaque(fh).done();
const lookup = (name: string) => op(15).opaque(name).done();
/** type, size, fileid; mode, owner, group, time_modify. */
const ATTRS = [(1 << 1) | (1 << 4) | (1 << 20), (1 << 1) | (1 << 4) | (1 << 5) | (1 << 21)];
const getattr = (...words: number[]) => op(9).bitmap(...words).done();
/** An operation's `[number, status]` head. */
const head = (r: R) => [r.u32(), r.u32()];
function attrs(r: R) {
  expect([r.u32(), r.u32(), r.u32()]).toEqual([2, ATTRS[0]!, ATTRS[1]!]);
  const a = new R(Buffer.from(r.opaque()));
  return { type: a.u32(), size: a.u64(), fileid: a.u64(), mode: a.u32(), owner: a.opaque().toString(), group: a.opaque().toString(), mtime: a.u64(), mtimeNs: a.u32() };
}

let server: Nfs4Server;
let c: Client;
const up = () => {
  server ??= serveNfs4(tree, { uid: 1000, gid: 1001 }, { anyPort: true });
  c ??= new Client(server.port);
  return c;
};
afterAll(() => {
  c?.close();
  server?.stop();
});

/** The handle of a path from the folder's top, as the kernel walks to it. */
async function fhOf(...names: string[]): Promise<Buffer> {
  const { status, r } = await up().compound([PUTROOTFH, ...names.map(lookup), GETFH]);
  expect(status).toBe(0);
  for (let i = 0; i <= names.length; i++) head(r);
  head(r);
  return Buffer.from(r.opaque());
}

test("the NFSv4 server: the mount's first calls (null, the root's handle and attributes, a client id)", async () => {
  const cl = up();
  const nul = await cl.rpc(0, Buffer.alloc(0));
  expect([nul.u32() >= 100, nul.u32(), nul.u32(), nul.u32(), nul.u32(), nul.u32()]).toEqual([true, 1, 0, 0, 0, 0]);
  const a = await cl.compound([PUTROOTFH, GETFH, getattr(...ATTRS)], { split: true });
  expect([a.status, a.n]).toEqual([0, 3]);
  expect(head(a.r)).toEqual([24, 0]);
  expect(head(a.r)).toEqual([10, 0]);
  expect(a.r.opaque().length).toBe(12);
  expect(head(a.r)).toEqual([9, 0]);
  expect(attrs(a.r)).toEqual({ type: 2, size: 4096, fileid: rootNode.ino, mode: 0o755, owner: "1000", group: "1001", mtime: 1_700_000_000, mtimeNs: 5 });
  // What the server says it supports names every attribute it answers, and nothing is answered that was not asked.
  const sup = await cl.compound([PUTROOTFH, getattr(1 | (1 << 10))]);
  head(sup.r);
  head(sup.r);
  expect([sup.r.u32(), sup.r.u32(), sup.r.u32()]).toEqual([2, 1 | (1 << 10), 0]);
  const vals = new R(Buffer.from(sup.r.opaque()));
  expect(vals.u32()).toBe(2);
  expect(vals.u32() & ATTRS[0]!).toBe(ATTRS[0]!);
  expect(vals.u32() & ATTRS[1]!).toBe(ATTRS[1]!);
  expect(vals.u32()).toBeGreaterThan(60); // the lease, in seconds
  // SETCLIENTID, its confirm, and a renewal; an id of another server is stale.
  const set = await cl.compound([op(35).fixed(new Uint8Array(8)).opaque("kernel").u32(0x40000000).opaque("tcp").opaque("127.0.0.1.0.0").u32(1).done()]);
  expect(set.status).toBe(0);
  head(set.r);
  const clientid = Buffer.from(set.r.fixed(8));
  const verf = Buffer.from(set.r.fixed(8));
  expect((await cl.compound([op(36).fixed(clientid).fixed(verf).done()])).status).toBe(0);
  expect((await cl.compound([op(30).fixed(clientid).done()])).status).toBe(0);
  expect((await cl.compound([op(30).fixed(new Uint8Array(8)).done()])).status).toBe(10022);
  // Minor version 1 is not spoken, nor another program or version.
  expect((await cl.compound([PUTROOTFH], { minor: 1 })).status).toBe(10021);
  const v3 = await cl.rpc(0, Buffer.alloc(0), { vers: 3 });
  expect([v3.u32() >= 100, v3.u32(), v3.u32(), v3.u32(), v3.u32(), v3.u32(), v3.u32(), v3.u32()]).toEqual([true, 1, 0, 0, 0, 2, 4, 4]);
});

test("the NFSv4 server: names are looked up (another case too), a link is read, a missing name and a computer that is away are errors", async () => {
  const cl = up();
  const a = await cl.compound([PUTROOTFH, lookup("docs"), lookup("big.bin"), getattr(...ATTRS)]);
  expect(a.status).toBe(0);
  for (let i = 0; i < 4; i++) head(a.r);
  expect(attrs(a.r)).toMatchObject({ type: 1, size: 300_000, mode: 0o644 });
  expect(((await cl.compound([putfh(await fhOf("A.TXT")), getattr(...ATTRS)])).status)).toBe(0);
  const l = await cl.compound([putfh(await fhOf("link")), getattr(...ATTRS), op(27).done()]);
  head(l.r);
  head(l.r);
  expect(attrs(l.r)).toMatchObject({ type: 5, size: 5 });
  expect(head(l.r)).toEqual([27, 0]);
  expect(l.r.opaque().toString()).toBe("a.txt");
  // The compound stops at the first failure and answers that operation's status alone.
  const miss = await cl.compound([PUTROOTFH, lookup("nope"), GETFH]);
  expect([miss.status, miss.n]).toEqual([2, 2]);
  head(miss.r);
  expect(head(miss.r)).toEqual([15, 2]);
  expect(miss.r.o).toBe(miss.r.b.length);
  expect((await cl.compound([PUTROOTFH, lookup("a.txt"), lookup("x")])).status).toBe(20); // not a directory
  expect((await cl.compound([putfh(await fhOf("away")), lookup("x")])).status).toBe(5); // EIO, not a hang
  expect((await cl.compound([PUTROOTFH, lookup("docs"), op(16).done(), GETFH])).status).toBe(0); // and back up
  expect((await cl.compound([PUTROOTFH, op(16).done()])).status).toBe(2);
  expect((await cl.compound([GETFH])).status).toBe(10020); // no handle named yet
  // A handle of another server (a machine agent that started again), or a made-up one.
  expect((await cl.compound([putfh(Buffer.alloc(12, 7))])).status).toBe(70);
  expect((await cl.compound([putfh(Buffer.alloc(5))])).status).toBe(10001);
  // What may be done: read and look up in a directory, read and execute a file; never change one.
  const acc = await cl.compound([PUTROOTFH, op(3).u32(0x3f).done(), lookup("run.sh"), op(3).u32(0x3f).done()]);
  head(acc.r);
  expect([...head(acc.r), acc.r.u32(), acc.r.u32()]).toEqual([3, 0, 0x3f, 0x03]);
  head(acc.r);
  expect([...head(acc.r), acc.r.u32(), acc.r.u32()]).toEqual([3, 0, 0x3f, 0x21]);
});

test("the NFSv4 server: a directory is listed in pieces, each name with its attributes, going on where the last piece ended", async () => {
  const cl = up();
  const fh = await fhOf("many");
  const openedBefore = calls.opened;
  const names: string[] = [];
  let cookie = 0;
  let pieces = 0;
  for (let eof = false; !eof; pieces++) {
    const d = await cl.compound([putfh(fh), op(26).u64(cookie).fixed(new Uint8Array(8)).u32(4096).u32(8192).bitmap(...ATTRS).done()]);
    expect(d.status).toBe(0);
    head(d.r);
    expect(head(d.r)).toEqual([26, 0]);
    const at = d.r.o;
    d.r.fixed(8);
    while (d.r.u32()) {
      cookie = d.r.u64();
      names.push(d.r.opaque().toString());
      expect(attrs(d.r)).toMatchObject({ type: 1, size: 1 });
    }
    eof = d.r.u32() === 1;
    expect(d.r.o - at).toBeLessThanOrEqual(8192);
  }
  expect(pieces).toBeGreaterThan(3);
  expect(names).toEqual([...many.kids!.keys()]);
  expect(calls.opened).toBe(openedBefore + 1); // a walk's step is said once, at the start
  // A piece too small for one name says so.
  const small = await cl.compound([putfh(fh), op(26).u64(0).fixed(new Uint8Array(8)).u32(64).u32(100).bitmap(...ATTRS).done()]);
  expect(small.status).toBe(10005);
  expect((await cl.compound([putfh(await fhOf("a.txt")), op(26).u64(0).fixed(new Uint8Array(8)).u32(4096).u32(8192).bitmap(...ATTRS).done()])).status).toBe(20);
});

test("the NFSv4 server: a file is opened, read to its end and closed; every write is refused", async () => {
  const cl = up();
  const dir = await fhOf("docs");
  const owner = new X().fixed(new Uint8Array(8)).opaque("owner-1").done();
  const open = (name: string, access = 1, create = false) => {
    const o = op(18).u32(1).u32(access).u32(0).fixed(owner);
    if (create) o.u32(1).u32(0).bitmap().opaque("");
    else o.u32(0);
    return o.u32(0).opaque(name).done();
  };
  const o = await cl.compound([putfh(dir), open("big.bin"), GETFH]);
  expect(o.status).toBe(0);
  head(o.r);
  expect(head(o.r)).toEqual([18, 0]);
  const stateid = Buffer.from(o.r.fixed(16));
  expect(stateid.readUInt32BE(0)).toBe(1);
  o.r.fixed(20); // the directory before and after
  expect([o.r.u32(), o.r.u32(), o.r.u32()]).toEqual([4, 0, 0]); // no confirm asked, nothing set, nothing delegated
  head(o.r);
  const fh = Buffer.from(o.r.opaque());
  expect(server.count.fids).toBe(1);
  // The same owner opening it again gets the same state, one step on.
  const again = await cl.compound([putfh(dir), open("big.bin")]);
  head(again.r);
  head(again.r);
  const s2 = Buffer.from(again.r.fixed(16));
  expect([s2.readUInt32BE(0), s2.subarray(4).equals(stateid.subarray(4))]).toEqual([2, true]);
  expect(server.count.fids).toBe(1);

  const read = async (off: number, len: number) => {
    const r = await cl.compound([putfh(fh), op(25).fixed(stateid).u64(off).u32(len).done()]);
    expect(r.status).toBe(0);
    head(r.r);
    head(r.r);
    return { eof: r.r.u32() === 1, data: Buffer.from(r.r.opaque()) };
  };
  // Several reads at once, as the kernel reads ahead.
  const [a, b, last] = await Promise.all([read(0, 131_072), read(131_072, 131_072), read(262_144, 131_072)]);
  expect([a.eof, b.eof, last.eof]).toEqual([false, false, true]);
  expect(Buffer.concat([a.data, b.data, last.data]).equals(Buffer.from(big))).toBe(true);
  expect((await read(300_000, 10)).data.length).toBe(0);
  expect((await cl.compound([putfh(dir), op(25).fixed(stateid).u64(0).u32(10).done()])).status).toBe(21);

  const closed = await cl.compound([putfh(fh), op(4).u32(2).fixed(s2).done(), getattr(...ATTRS)]);
  expect([closed.status, closed.n]).toEqual([0, 3]);
  expect(server.count.fids).toBe(0);

  // Opened to write, created, written, changed, removed, renamed, linked: a read-only file system, each time.
  expect((await cl.compound([putfh(dir), open("big.bin", 3)])).status).toBe(30);
  expect((await cl.compound([putfh(dir), open("new.txt", 2, true)])).status).toBe(30);
  expect((await cl.compound([putfh(dir), open("new.txt")])).status).toBe(2);
  expect((await cl.compound([putfh(dir), open("..")])).status).toBe(2);
  expect((await cl.compound([putfh(fh), op(38).fixed(stateid).u64(0).u32(0).opaque("x").done()])).status).toBe(30);
  for (const n of [5, 6, 11, 28, 29]) expect((await cl.compound([putfh(fh), op(n).done()])).status).toBe(30);
  // SETATTR's failure carries the (empty) list of what was set.
  const set = await cl.compound([putfh(fh), op(34).fixed(stateid).bitmap().opaque("").done()]);
  expect(set.status).toBe(30);
  head(set.r);
  expect([...head(set.r), set.r.u32()]).toEqual([34, 30, 0]);
  expect(set.r.o).toBe(set.r.b.length);
  // An operation that does not exist is answered as illegal; a call cut short is bad, and the connection lives on.
  const bad = await cl.compound([op(9999).done()]);
  expect(bad.status).toBe(10044);
  expect(head(bad.r)).toEqual([10044, 10044]);
  expect((await cl.compound([PUTROOTFH, op(15).u32(400).done()])).status).toBe(10036);
  expect((await cl.compound([PUTROOTFH, GETFH])).status).toBe(0);
  expect(server.count.faults).toBe(0);
});

test("the NFSv4 server answers only the kernel: a caller from an unprivileged port is hung up on", async () => {
  const strict = serveNfs4(tree, { uid: 1, gid: 1 });
  const other = new Client(strict.port);
  try {
    await Promise.race([other.rpc(0, Buffer.alloc(0)), new Promise((r) => setTimeout(r, 300))]);
    expect(other.closed).toBe(true);
  } finally {
    other.close();
    strict.stop();
  }
});
