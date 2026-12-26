import { expect } from "bun:test";
import { existsSync, mkdirSync, readFileSync, symlinkSync, truncateSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { join } from "node:path";
import type { ProjectionFetch, ProjectionListing } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_MAX_BYTES } from "@cloud-ts/protocol/ext/folder";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { ERRNO, serveP9 } from "../apps/machine/src/ext/projection-9p.ts";
import { type Fetcher, ProjectedTree } from "../apps/machine/src/ext/projection.ts";
import { ProjectionError, ProjectionSource, projectionHides } from "../packages/client/src/projection.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";
import { git, tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// A folder too big to copy, projected: what the person's computer serves (and refuses), what
// the machine keeps, the 9p server the kernel mounts, and the control plane's relay between
// them. The mount itself needs Linux and root: server/e2e (a real VM) covers it.

const dir = tempReal("cloud-ts-projection-");
let app: Plane;
const bridges: { close(): void }[] = [];
const kept: Record<string, string | undefined> = {};

/** A folder with a repository in it, a link out of it, and files a chat must not see. */
function folder(): string {
  const f = join(dir, "work");
  if (existsSync(f)) return f;
  mkdirSync(join(f, "docs", "deep", "er"), { recursive: true });
  mkdirSync(join(f, "node_modules", "pkg"), { recursive: true });
  writeFileSync(join(f, "a.txt"), "hello\n");
  writeFileSync(join(f, "docs", "b.md"), "b".repeat(3_000_000));
  writeFileSync(join(f, "docs", "deep", "er", "c.txt"), "c\n");
  writeFileSync(join(f, "node_modules", "pkg", "index.js"), "module.exports = 1;\n");
  writeFileSync(join(f, ".env"), "TOKEN=1\n");
  writeFileSync(join(f, "id_rsa"), "key\n");
  symlinkSync("a.txt", join(f, "link"));
  writeFileSync(join(dir, "outside.txt"), "not yours\n");
  symlinkSync(join(dir, "outside.txt"), join(f, "out-file"));
  symlinkSync(dir, join(f, "out-dir"));
  const repo = join(f, "repo");
  mkdirSync(repo);
  git(repo, "init", "-q");
  writeFileSync(join(repo, ".env"), "TRACKED=1\n");
  writeFileSync(join(repo, ".env.local"), "UNTRACKED=1\n");
  git(repo, "add", ".env");
  git(repo, "-c", "user.email=a@b.c", "-c", "user.name=t", "commit", "-qm", "init");
  return f;
}

beforeAll(async () => {
  for (const [k, v] of Object.entries({ ECHO_TOKEN_MS: "1" })) {
    kept[k] = process.env[k];
    process.env[k] = v;
  }
  app = await start({ port: 0, dataDir: join(dir, "control"), pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-proj" });
}, 60_000);

afterAll(() => {
  for (const b of bridges) b.close();
  app.stop();
  for (const [k, v] of Object.entries(kept)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  removeDir(dir);
});

const names = (l: ProjectionListing, path: string) => l.dirs[path]!.map((e) => e.n).sort();
const code = async (f: () => unknown) => {
  try {
    await f();
  } catch (e) {
    return e instanceof ProjectionError ? e.code : String(e);
  }
  return "ok";
};

test("the computer serves what is inside the folder and nothing else", async () => {
  const src = new ProjectionSource(folder());
  // With all the time it wants for what lies below (it stops after a moment otherwise, and a loaded computer sent less).
  const l = await src.list("", undefined, [], undefined, 30_000);
  // Credentials stay; links are links (their text), also the ones that point out of the folder.
  expect(names(l, "")).toEqual(["a.txt", "docs", "link", "node_modules", "out-dir", "out-file", "repo"]);
  expect(l.dirs[""]!.find((e) => e.n === "out-dir")).toMatchObject({ t: "l", l: dir });
  expect(l.dirs[""]!.find((e) => e.n === "a.txt")).toMatchObject({ t: "f", s: 6 });
  // The directories below came with the one question, but not a dependency folder's insides.
  expect(names(l, "docs")).toEqual(["b.md", "deep"]);
  expect(names(l, "docs/deep/er")).toEqual(["c.txt"]);
  expect(l.dirs["node_modules"]).toBeUndefined();
  expect(names(await src.list("node_modules"), "node_modules")).toEqual(["pkg"]);
  // A credential-named file git tracks comes (a copied folder brings it too); an untracked one does not.
  expect(names(l, "repo")).toEqual([".env", ".git"]);
  expect(new TextDecoder().decode(src.read("repo/.env", 0, 100))).toBe("TRACKED=1\n");

  expect(new TextDecoder().decode(src.read("a.txt", 0, 100))).toBe("hello\n");
  expect(new TextDecoder().decode(src.read("a.txt", 2, 2))).toBe("ll");
  expect(src.read("a.txt", 100, 10).length).toBe(0);
  for (const bad of ["../outside.txt", "docs/../../outside.txt", "/etc/passwd", "docs//b.md", ".", "a.txt\0", ".env", "id_rsa", "repo/.env.local", "nope"]) expect(await code(() => src.read(bad, 0, 10))).toBe("ENOENT");
  // A link is never followed: not as a file, and not as a directory on the way.
  expect(await code(() => src.read("out-file", 0, 10))).toBe("ENOENT");
  expect(await code(() => src.read("link", 0, 10))).toBe("ENOENT");
  expect(await code(() => src.list("out-dir"))).toBe("ENOTDIR");
  expect(await code(() => src.read("out-dir/outside.txt", 0, 10))).toBe("ENOENT");
  expect(await code(() => src.list("a.txt"))).toBe("ENOTDIR");
  expect(await code(() => src.read("docs", 0, 10))).toBe("EISDIR");
});

test("credential names", () => {
  for (const n of [".env", ".env.production", "id_ed25519", "server.pem", ".npmrc", ".DS_Store"]) expect(projectionHides(n)).toBe(true);
  for (const n of [".env.example", "environment.ts", "README.md", "tokens.ts"]) expect(projectionHides(n)).toBe(false);
});

/** The machine's tree over a source, counting the questions that reach the computer. */
function treeOver(src: ProjectionSource, name: string) {
  const asked: ProjectionFetch[] = [];
  let down = false;
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    if (down) throw new Error("the link is down");
    try {
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    } catch (e) {
      return Response.json({ code: e instanceof ProjectionError ? e.code : "EIO" }, { status: 404 });
    }
  };
  const tree = new ProjectedTree(src.projection(), fetcher, join(dir, "cache", name));
  return { tree, asked, setDown: (v: boolean) => (down = v) };
}

test("the machine asks once: a listing brings the folders below it, bytes are kept, and a computer that is away is an I/O error", async () => {
  const src = new ProjectionSource(folder());
  const { tree, asked, setDown } = treeOver(src, "tree");
  const top = await tree.children(tree.root);
  expect([...top.keys()].sort()).toEqual(["a.txt", "docs", "link", "node_modules", "out-dir", "out-file", "repo"]);
  const docs = await tree.children(top.get("docs")!);
  const deep = await tree.children((await tree.children(docs.get("deep")!)).get("er")!);
  expect([...deep.keys()]).toEqual(["c.txt"]);
  expect(asked.length).toBe(1); // one listing answered all of it

  const big = docs.get("b.md")!;
  expect(big.size).toBe(3_000_000);
  const part = await tree.read(big, 1_500_000, 1000);
  expect(part.length).toBe(1000);
  expect(part.every((b) => b === 98)).toBe(true);
  const whole = await tree.read(big, 0, 3_000_000);
  expect(whole.length).toBe(3_000_000);
  expect(whole[2_999_999]).toBe(98);
  const reads = asked.filter((a) => a.op === "read").length;
  expect(reads).toBe(3); // the piece in the middle, then what is before it and what is after it, each asked once
  expect((await tree.read(big, 5, 10)).length).toBe(10);
  expect(asked.filter((a) => a.op === "read").length).toBe(reads); // kept: nothing more is asked
  expect((await tree.read(big, 3_000_000, 10)).length).toBe(0);

  // The computer goes away: what is here still reads, anything else is EIO at once.
  setDown(true);
  expect((await tree.read(big, 0, 100)).length).toBe(100);
  expect(await tree.read(top.get("a.txt")!, 0, 10).catch((e) => e.errno)).toBe(ERRNO.EIO);
  expect(await tree.children(top.get("node_modules")!).catch((e) => e.errno)).toBe(ERRNO.EIO);
  setDown(false);
  expect(new TextDecoder().decode(await tree.read(top.get("a.txt")!, 0, 10))).toBe("hello\n");
  expect([...(await tree.children(top.get("node_modules")!)).keys()]).toEqual(["pkg"]);
});

test("a small answer is filled with the folders beside the asked one, another spelling of a name's case is found, and a second read in a directory brings its other small files", async () => {
  const f = join(dir, "near");
  for (const d of ["src/a", "src/b/inner", "lib"]) mkdirSync(join(f, d), { recursive: true });
  for (const n of ["one.ts", "two.ts", "three.ts"]) writeFileSync(join(f, "src", "a", n), `${n}\n`);
  writeFileSync(join(f, "src", "b", "inner", "x.ts"), "x\n");
  writeFileSync(join(f, "lib", "README.md"), "lib\n");
  const src = new ProjectionSource(f);

  // The machine walks down: the folder, then `src` (each answer here too small to bring more).
  expect(Object.keys((await src.list("", 1)).dirs)).toEqual([""]);
  expect(Object.keys((await src.list("src", 1)).dirs)).toEqual(["src"]);
  // Asked for one directory with a budget only it fits in: nothing else comes.
  expect(Object.keys((await src.list("src/a", 3)).dirs)).toEqual(["src/a"]);
  // With room: the ones beside it and below those. Not what is beside the folder's own top level.
  expect(Object.keys((await src.list("src/a")).dirs).sort()).toEqual(["src/a", "src/b", "src/b/inner"]);
  // What was sent is not sent twice beside an asked directory: `src/b` came with `src/a`, so `src/a` asked again brings only itself.
  expect(Object.keys((await src.list("src/a")).dirs)).toEqual(["src/a"]);
  // Below an asked directory it is: a machine that asks for a directory holds nothing under it (it forgot it, deepest first).
  expect(Object.keys((await src.list("src/b")).dirs).sort()).toEqual(["src/b", "src/b/inner"]);
  // A machine that starts over asks for the folder again and is told everything again.
  expect(Object.keys((await src.list("")).dirs).sort()).toEqual(["", "lib", "src", "src/a", "src/b", "src/b/inner"]);

  const { tree, asked } = treeOver(src, "near");
  const top = await tree.children(tree.root);
  const a = await tree.children((await tree.children(top.get("src")!)).get("a")!);
  expect(asked.length).toBe(1);
  // Case: found only when the computer's disk would find it.
  expect(tree.fold(top.get("lib")!, "readme.md")?.name ?? null).toBe(src.projection().fold ? "README.md" : null);
  const folding = new ProjectedTree({ ...src.projection(), fold: true }, async (ask) => Response.json((await src.answer(ask) as { json: ProjectionListing }).json), join(dir, "cache", "fold"));
  const lib = (await folding.children(folding.root)).get("lib")!;
  await folding.children(lib);
  expect(folding.fold(lib, "readme.MD")?.name).toBe("README.md");
  expect(folding.fold(lib, "nope")).toBeUndefined();

  // An answer that lands before the one carrying its parent is kept, not lost: nothing is asked twice.
  const late = new ProjectionSource(f);
  const order = new ProjectedTree(
    late.projection(),
    async (q) => {
      const ask = q as { path?: string };
      if (ask.path === "") return Response.json({ dirs: { "": (await late.list("", 1)).dirs[""], "src/b/inner": [{ n: "x.ts", t: "f", m: 0o644, s: 2, mt: 1 }] } });
      if (ask.path === "src") return Response.json({ dirs: { src: (await late.list("src", 1)).dirs.src, "src/b": (await late.list("src/b", 1)).dirs["src/b"] } });
      throw new Error(`asked again: ${ask.path}`);
    },
    join(dir, "cache", "order"),
  );
  const s1 = await order.children((await order.children(order.root)).get("src")!);
  const inner = await order.children((await order.children(s1.get("b")!)).get("inner")!);
  expect([...inner.keys()]).toEqual(["x.ts"]);

  // One read asks for one file; the second brings the third along.
  await tree.read(a.get("one.ts")!, 0, 10);
  expect(asked.filter((q) => q.op === "read").length).toBe(1);
  await tree.read(a.get("two.ts")!, 0, 10);
  for (let i = 0; i < 50 && asked.filter((q) => q.op === "read").length < 3; i++) await new Promise((r) => setTimeout(r, 10));
  expect(asked.filter((q) => q.op === "read").map((q) => q.path).sort()).toEqual(["src/a/one.ts", "src/a/three.ts", "src/a/two.ts"]);
  expect(new TextDecoder().decode(await tree.read(a.get("three.ts")!, 0, 10))).toBe("three.ts\n");
  expect(asked.filter((q) => q.op === "read").length).toBe(3);
});

// ---------- the 9p server, as the kernel's client talks to it ----------

/** A 9P2000.L client of just the calls below. */
async function p9(path: string) {
  const sock = connect(path);
  await new Promise<void>((res, rej) => sock.once("connect", res).once("error", rej));
  let inbox = Buffer.alloc(0);
  const waiting = new Map<number, (m: Buffer) => void>();
  sock.on("data", (d: Buffer) => {
    inbox = Buffer.concat([inbox, d]);
    while (inbox.length >= 4 && inbox.length >= inbox.readUInt32LE(0)) {
      const size = inbox.readUInt32LE(0);
      const m = inbox.subarray(0, size);
      inbox = inbox.subarray(size);
      waiting.get(m.readUInt16LE(5))?.(Buffer.from(m));
    }
  });
  let tag = 1;
  const str = (s: string) => {
    const b = Buffer.from(s);
    const h = Buffer.alloc(2);
    h.writeUInt16LE(b.length);
    return Buffer.concat([h, b]);
  };
  const u32 = (n: number) => {
    const b = Buffer.alloc(4);
    b.writeUInt32LE(n);
    return b;
  };
  const u64 = (n: number) => {
    const b = Buffer.alloc(8);
    b.writeBigUInt64LE(BigInt(n));
    return b;
  };
  /** The reply's body; throws the errno of an Rlerror. */
  const call = (type: number, ...body: Buffer[]) =>
    new Promise<Buffer>((res, rej) => {
      const t = tag++;
      const payload = Buffer.concat(body);
      const h = Buffer.alloc(7);
      h.writeUInt32LE(7 + payload.length);
      h[4] = type;
      h.writeUInt16LE(t, 5);
      waiting.set(t, (m) => (m[4] === 7 ? rej(m.readUInt32LE(7)) : m[4] === type + 1 ? res(m.subarray(7)) : rej(new Error(`reply ${m[4]} to ${type}`))));
      sock.write(Buffer.concat([h, payload]));
    });
  return {
    version: async () => (await call(100, u32(1 << 20), str("9P2000.L"))).subarray(6).toString(),
    attach: (fid: number) => call(104, u32(fid), u32(0xffffffff), str("root"), str(""), u32(0)),
    walk: async (fid: number, newfid: number, ...parts: string[]) => {
      const h = Buffer.alloc(2);
      h.writeUInt16LE(parts.length);
      return (await call(110, u32(fid), u32(newfid), h, ...parts.map(str))).readUInt16LE(0);
    },
    getattr: async (fid: number) => {
      const b = await call(24, u32(fid), u64(0x7ff));
      return { mode: b.readUInt32LE(21), uid: b.readUInt32LE(25), size: Number(b.readBigUInt64LE(49)), mtime: Number(b.readBigUInt64LE(89)) };
    },
    open: (fid: number, flags: number) => call(12, u32(fid), u32(flags)),
    read: async (fid: number, off: number, count: number) => {
      const b = await call(116, u32(fid), u64(off), u32(count));
      return b.subarray(4, 4 + b.readUInt32LE(0));
    },
    readdir: async (fid: number) => {
      const out: string[] = [];
      for (let off = 0; ; ) {
        const b = await call(40, u32(fid), u64(off), u32(4096));
        const n = b.readUInt32LE(0);
        if (!n) return out;
        for (let o = 4; o < 4 + n; ) {
          off = Number(b.readBigUInt64LE(o + 13));
          const len = b.readUInt16LE(o + 22);
          out.push(b.subarray(o + 24, o + 24 + len).toString());
          o += 24 + len;
        }
      }
    },
    readlink: async (fid: number) => (await call(22, u32(fid))).subarray(2).toString(),
    raw: call,
    u32,
    u64,
    str,
    close: () => sock.destroy(),
  };
}

test("the 9p server: walks, stats, lists, reads and links; every write is refused", async () => {
  const src = new ProjectionSource(folder());
  const { tree } = treeOver(src, "p9");
  const server = serveP9(tree, join(dir, "9p.sock"), { uid: 1234, gid: 5678 });
  const c = await p9(server.path);
  try {
    expect(await c.version()).toBe("9P2000.L");
    await c.attach(0);
    expect((await c.readdir(0)).sort()).toEqual([".", "..", "a.txt", "docs", "link", "node_modules", "out-dir", "out-file", "repo"]);
    expect(await c.walk(0, 1, "docs", "b.md")).toBe(2);
    const st = await c.getattr(1);
    expect(st).toMatchObject({ mode: 0o100644, uid: 1234, size: 3_000_000 });
    expect(st.mtime).toBeGreaterThan(1_600_000_000);
    await c.open(1, 0);
    const d = await c.read(1, 2_999_990, 4096);
    expect(d.toString()).toBe("b".repeat(10));
    expect((await c.read(1, 0, 1 << 20)).length).toBe((1 << 20) - 24); // capped to the message size
    expect((await c.getattr(0)).mode & 0o170000).toBe(0o040000);
    await c.walk(0, 2, "link");
    expect(await c.readlink(2)).toBe("a.txt");
    // A name that is not there, a name below a file, and the first names of a walk that ends early.
    expect(await c.walk(0, 3, "nope").catch((e) => e)).toBe(ERRNO.ENOENT);
    expect(await c.walk(0, 3, ".env").catch((e) => e)).toBe(ERRNO.ENOENT);
    expect(await c.walk(0, 3, "a.txt", "x").catch((e) => e)).toBe(1 === 1 ? 1 : 0); // one name resolved; fid 3 is not made
    expect(await c.getattr(3).catch((e) => e)).toBe(ERRNO.EBADF);
    // Nothing is ever written: open for writing, create, mkdir, unlink, rename, setattr.
    expect(await c.open(1, 1).catch((e) => e)).toBe(ERRNO.EROFS);
    expect(await c.open(1, 0o1000).catch((e) => e)).toBe(ERRNO.EROFS);
    for (const type of [14, 16, 18, 20, 26, 70, 72, 74, 76, 118, 122]) expect(await c.raw(type, c.u32(0), c.str("x"), c.u32(0), c.u32(0), c.u32(0)).catch((e) => e)).toBe(ERRNO.EROFS);
    // xattrs (the overlay asks for its own on every lower directory): none.
    expect(await c.raw(30, c.u32(0), c.u32(9), c.str("trusted.overlay.opaque")).catch((e) => e)).toBe(ERRNO.EOPNOTSUPP);
  } finally {
    c.close();
    server.stop();
  }
});

test("the 9p server: a flushed request is never answered (the kernel drops the connection on an answer it did not ask for)", async () => {
  const src = new ProjectionSource(folder());
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  const tree = new ProjectedTree(
    src.projection(),
    async (ask) => {
      if (ask.op === "read") await gate; // the computer is slow to answer a read
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    },
    join(dir, "cache", "flush"),
  );
  const server = serveP9(tree, join(dir, "9p-flush.sock"), { uid: 1, gid: 1 });
  const sock = connect(server.path);
  await new Promise<void>((res) => sock.once("connect", () => res()));
  const got: { type: number; tag: number }[] = [];
  let inbox = Buffer.alloc(0);
  sock.on("data", (d: Buffer) => {
    inbox = Buffer.concat([inbox, d]);
    while (inbox.length >= 4 && inbox.length >= inbox.readUInt32LE(0)) {
      got.push({ type: inbox[4]!, tag: inbox.readUInt16LE(5) });
      inbox = inbox.subarray(inbox.readUInt32LE(0));
    }
  });
  const msg = (type: number, tag: number, ...body: Buffer[]) => {
    const payload = Buffer.concat(body);
    const h = Buffer.alloc(7);
    h.writeUInt32LE(7 + payload.length);
    h[4] = type;
    h.writeUInt16LE(tag, 5);
    sock.write(Buffer.concat([h, payload]));
  };
  const u = (n: number, bytes = 4) => {
    const b = Buffer.alloc(bytes);
    if (bytes === 2) b.writeUInt16LE(n);
    else if (bytes === 8) b.writeBigUInt64LE(BigInt(n));
    else b.writeUInt32LE(n);
    return b;
  };
  const s = (x: string) => Buffer.concat([u(x.length, 2), Buffer.from(x)]);
  try {
    msg(100, 1, u(1 << 20), s("9P2000.L"));
    msg(104, 2, u(0), u(0xffffffff), s("u"), s(""), u(0));
    msg(110, 3, u(0), u(1), u(1, 2), s("a.txt"));
    await until(() => got.length === 3);
    msg(116, 7, u(1), u(0, 8), u(100)); // a read that waits for the computer
    await Bun.sleep(50);
    msg(108, 8, u(7, 2)); // the reader was interrupted: flush tag 7
    await until(() => got.some((g) => g.tag === 8));
    release();
    msg(24, 7, u(1), u(0x7ff, 8)); // the kernel uses tag 7 again
    await until(() => got.filter((g) => g.tag === 7).length >= 1);
    await Bun.sleep(100);
    // One answer on tag 7, and it is the getattr's (25), not the flushed read's (117).
    expect(got.filter((g) => g.tag === 7)).toEqual([{ type: 25, tag: 7 }]);
    expect(server.count.faults).toBe(0);
  } finally {
    sock.destroy();
    server.stop();
  }
});

// ---------- through the bridge and the control plane ----------

function bridge(env: Record<string, string> = {}) {
  const updates: (Json & { sessionUpdate: string })[] = [];
  const logs: string[] = [];
  let cmux!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => cmux.feed(line)));
  cmux = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  cmux.onNotify = (method, p) => {
    if (method === "session/update") updates.push(p.update as (typeof updates)[number]);
  };
  const b = new Bridge(peer, {
    baseUrl: app.url,
    token: "tok-proj",
    agent: "echo",
    size: "sm",
    statePath: join(dir, "bridge", "sessions.json"),
    log: (l) => logs.push(l),
    env: { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_HOST: "off", ...env },
  });
  bridges.push(b);
  return { cmux, updates, logs };
}

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 30_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(10)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}

test("through the bridge: a folder over the cap is projected, and only its chat's machine may read it, through the control plane", async () => {
  const f = folder();
  // Over the copy's cap: sparse files, big by size.
  const each = 45 * 1024 * 1024;
  for (let i = 0; i * each <= FOLDER_MAX_BYTES; i++) {
    writeFileSync(join(f, `part${i}.bin`), "");
    truncateSync(join(f, `part${i}.bin`), each);
  }
  const b = bridge();
  await b.cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.cmux.request<{ sessionId: string }>("session/new", { cwd: f, mcpServers: [] });
  const before = new Set(app.control.listThreads().map((t) => t.id));
  const turn = b.cmux.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "Reply with exactly: here" }] }).catch((e) => e);
  // The thread is asked for with the folder named as projected: nothing was packed or uploaded.
  const t = await until(() => app.control.listThreads().find((x) => !before.has(x.id)));
  await until(() => b.logs.find((l) => l.includes("projected")));
  const row = await until(() => app.sql.get<{ id: string; machine_id: string; name: string }>("SELECT id, machine_id, name FROM folder_projections WHERE name = 'work'"));
  expect(row.machine_id).toBe(t.machineId!);
  expect(app.sql.get<{ n: number }>("SELECT COUNT(*) AS n FROM move_blobs")!.n).toBe(0);

  // The machine's questions, as its link token asks them.
  const token = app.control.machineToken(row.machine_id)!;
  const ask = (body: unknown, machine = row.machine_id, tok = token) =>
    fetch(`${app.url}/v1/folders/machine/${row.id}/fetch?machine=${machine}&token=${tok}`, { method: "POST", body: JSON.stringify(body) });
  const listing = (await (await ask({ op: "list", path: "" })).json()) as ProjectionListing;
  expect(listing.dirs[""]!.map((e) => e.n)).toContain("a.txt");
  expect(listing.dirs[""]!.map((e) => e.n)).not.toContain(".env");
  expect(await (await ask({ op: "read", path: "a.txt", off: 0, len: 100 })).text()).toBe("hello\n");
  // What changed on the computer since the machine last asked goes the same way. The machine began with the folder's
  // listing while the folder was watched: the first answer says nothing changed (not "anything may have", which made
  // it read again all it had just been sent), the next names the folder.
  const began = (await (await ask({ op: "changes", since: "" })).json()) as { at: string; all?: boolean; dirs?: string[] };
  expect([typeof began.at, began.all, began.dirs]).toEqual(["string", undefined, []]);
  await Bun.sleep(500);
  writeFileSync(join(f, "made-later.txt"), "later\n");
  const named = await until(async () => {
    const c = (await (await ask({ op: "changes", since: began.at })).json()) as { at: string; dirs?: string[]; all?: boolean };
    return c.dirs?.includes("") ? c : null;
  });
  expect(named.all).toBeUndefined();
  const again = (await (await ask({ op: "list", path: "", only: true })).json()) as ProjectionListing;
  expect([Object.keys(again.dirs), again.dirs[""]!.map((e) => e.n).includes("made-later.txt")]).toEqual([[""], true]);
  expect((await ask({ op: "changes", since: "x".repeat(100) })).status).toBe(200); // a `since` too long is asked as none
  const missing = await ask({ op: "read", path: "nope", off: 0, len: 1 });
  expect([missing.status, ((await missing.json()) as { code: string }).code]).toEqual([404, "ENOENT"]);
  expect((await ask({ op: "read", path: "../outside.txt", off: 0, len: 10 })).status).toBe(400);
  expect(((await (await ask({ op: "read", path: ".env", off: 0, len: 10 })).json()) as { code: string }).code).toBe("ENOENT");
  // No other machine, no wrong token, no person's token.
  expect((await ask({ op: "list", path: "" }, row.machine_id, "wrong")).status).toBe(403);
  expect((await ask({ op: "list", path: "" }, "m_other", token)).status).toBe(403);
  expect((await fetch(`${app.url}/v1/folders/machine/${row.id}/fetch`, { method: "POST", headers: { authorization: "Bearer tok-proj" }, body: "{}" })).status).toBe(403);
  // The computer's own file is untouched, and nothing of the folder is stored by the control plane.
  expect(readFileSync(join(f, "a.txt"), "utf8")).toBe("hello\n");

  if (process.platform !== "linux") {
    // The local driver's machine is this computer: the mount needs Linux, and the start says so.
    await until(() => app.control.getThread(t.id)?.status === "error");
    expect(JSON.stringify(app.control.events(t.id, 0))).toContain("needs a Linux machine");
  }
  void turn;
}, 60_000);

test("through the bridge: CMUX_CLOUD_V2_PROJECTION=always links a folder small enough to copy, and nothing of it is uploaded", async () => {
  const f = join(dir, "little");
  mkdirSync(f, { recursive: true });
  writeFileSync(join(f, "only.txt"), "small\n");
  const b = bridge({ CMUX_CLOUD_V2_PROJECTION: "always" });
  await b.cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.cmux.request<{ sessionId: string }>("session/new", { cwd: f, mcpServers: [] });
  const turn = b.cmux.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "Reply with exactly: here" }] }).catch((e) => e);
  const row = await until(() => app.sql.get<{ id: string; machine_id: string }>("SELECT id, machine_id FROM folder_projections WHERE name = 'little'"));
  await until(() => b.logs.find((l) => l.includes("little") && l.includes("projected")));
  const token = app.control.machineToken(row.machine_id)!;
  const r = await fetch(`${app.url}/v1/folders/machine/${row.id}/fetch?machine=${row.machine_id}&token=${token}`, { method: "POST", body: JSON.stringify({ op: "read", path: "only.txt", off: 0, len: 100 }) });
  expect(await r.text()).toBe("small\n");
  void turn;
}, 60_000);

test("through the bridge: where the backend's machines link folders, a small folder is linked with nothing asked; where they do not, it is copied", async () => {
  const caps = (app.control as unknown as { o: { driver: { capabilities: { linksFolders?: boolean } } } }).o.driver.capabilities;
  const start = async (name: string) => {
    const f = join(dir, name);
    mkdirSync(f, { recursive: true });
    writeFileSync(join(f, "only.txt"), "small\n");
    const b = bridge();
    await b.cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const { sessionId } = await b.cmux.request<{ sessionId: string }>("session/new", { cwd: f, mcpServers: [] });
    void b.cmux.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "Reply with exactly: here" }] }).catch((e) => e);
    return b;
  };
  caps.linksFolders = true;
  try {
    const linked = await start("linked-by-default");
    await until(() => app.sql.get<{ id: string }>("SELECT id FROM folder_projections WHERE name = 'linked-by-default'"));
    await until(() => linked.logs.find((l) => l.includes("linked-by-default") && l.includes("projected")));
  } finally {
    delete caps.linksFolders;
  }
  const copied = await start("copied-by-default");
  await until(() => copied.logs.find((l) => l.includes("copied-by-default") && !l.includes("projected")));
  expect(app.sql.get<{ id: string }>("SELECT id FROM folder_projections WHERE name = 'copied-by-default'")).toBeFalsy();
}, 60_000);

test("a walk of everything is a few questions: what is below a dependency folder comes with it, and a walk into several brings the rest unasked", async () => {
  const f = join(dir, "heavy");
  for (const app of ["one", "two", "three", "four", "five"]) {
    for (const d of ["src", "dist/assets", "node_modules/pkg/dist", "node_modules/pkg/node_modules/dep/build"]) mkdirSync(join(f, app, d), { recursive: true });
    writeFileSync(join(f, app, "node_modules", "pkg", "node_modules", "dep", "build", "x.js"), "x\n");
  }
  const src = new ProjectionSource(f);
  // A search that keeps out of them (`rg`, `git status`) is not sent them: the top brings the apps and their sources only.
  const listed = (await src.list("")).dirs;
  const top = Object.keys(listed);
  // A walk goes in the order the folder lists its directories, which is each file system's own: the asked one is the first.
  const [a, b, ...others] = listed[""]!.filter((e) => e.t === "d").map((e) => e.n) as [string, string, ...string[]];
  expect(others).toHaveLength(3);
  const last = others.at(-1)!;
  // The same inside one: only what is listed after the asked directory comes with it.
  const [heavy, heavier] = listed[b]!.map((e) => e.n).filter((n) => n !== "src") as [string, string];
  expect([heavy, heavier].sort()).toEqual(["dist", "node_modules"]);
  const below: Record<string, string> = { dist: "assets", node_modules: "pkg/node_modules/dep/build" };
  expect(top.filter((d) => /node_modules|dist/.test(d))).toEqual([]);
  expect(top).toContain("one/src");
  // Asked for one, everything below it comes in the one answer, also the `dist`, `build` and `node_modules` inside it.
  const nm = Object.keys((await src.list(`${a}/node_modules`)).dirs).sort();
  expect(nm).toEqual([`${a}/node_modules`, `${a}/node_modules/pkg`, `${a}/node_modules/pkg/dist`, `${a}/node_modules/pkg/node_modules`, `${a}/node_modules/pkg/node_modules/dep`, `${a}/node_modules/pkg/node_modules/dep/build`]);
  // The second and third such question: this is `find` or `du`. The rest of the folder comes without being asked for.
  await src.list(`${a}/dist`);
  const rest = Object.keys((await src.list(`${b}/${heavy}`)).dirs);
  for (const d of [`${b}/${heavy}/${below[heavy]}`, `${b}/${heavier}/${below[heavier]}`, `${last}/node_modules/pkg/dist`, `${last}/dist/assets`]) expect(rest).toContain(d);
  expect(src.stats.lists).toBe(4);
});

test("a machine holds a bounded number of entries: the directories read longest ago are forgotten deepest first, and read again when something comes back", async () => {
  const f = join(dir, "many");
  for (let i = 0; i < 40; i++) {
    mkdirSync(join(f, "all", `d${i}`, "sub"), { recursive: true });
    for (let k = 0; k < 70; k++) writeFileSync(join(f, "all", `d${i}`, "sub", `f${k}.txt`), `${i}.${k}\n`);
  }
  const src = new ProjectionSource(f);
  const asked: ProjectionFetch[] = [];
  const tree = new ProjectedTree(src.projection(), async (ask) => { asked.push(ask); if (ask.op === "list") return Response.json(await src.list(ask.path, 2000, ask.forgot, ask.walk)); const a = await src.answer(ask); return new Response((a as { bytes: Uint8Array<ArrayBuffer> }).bytes); }, join(dir, "cache", "many"), 1200);
  const top = await tree.children((await tree.children(tree.root)).get("all")!);
  // The first answer brought 2,000 entries of the 2,881: over the cap, the oldest leaves went, the top stayed.
  // What one answer brought is never dropped while it is the newest (the walk reads it next): the bound is the cap and one answer.
  expect(tree.stats.nodes).toBeLessThanOrEqual(1200 + 2000);
  expect(top.size).toBe(40);
  // A file held open from before its directory was forgotten still reads.
  const d0 = await tree.children((await tree.children(top.get("d0")!)).get("sub")!);
  const file = d0.get("f3.txt")!;
  // Walk everything, as `find` does: every directory answers, whatever was forgotten on the way.
  let files = 0;
  for (const d of top.values()) for (const s of (await tree.children(d)).values()) files += (await tree.children(s)).size;
  expect(files).toBe(2800);
  expect(tree.stats.forgotten).toBeGreaterThan(0);
  expect(tree.stats.nodes).toBeLessThanOrEqual(1200 + 2000);
  expect(new TextDecoder().decode(await tree.read(file, 0, 10))).toBe("0.3\n");
  // What an answer brings ahead of the walk is kept when the next answer comes, also where the two overlap:
  // a walk at the cap asks once per answer's worth, never once per directory.
  const over = new ProjectionSource(f);
  const overAsked: string[] = [];
  const small = new ProjectedTree(over.projection(), async (ask) => { if (ask.op !== "list") throw new Error("no reads here"); overAsked.push(ask.path); return Response.json(await over.list(ask.path, 400, ask.forgot, "deep")); }, join(dir, "cache", "many2"), 600);
  const overTop = await small.children((await small.children(small.root)).get("all")!);
  for (const d of overTop.values()) {
    small.opened(d);
    for (const s of (await small.children(d)).values()) {
      small.opened(s);
      await small.children(s);
    }
  }
  expect(small.stats.forgotten).toBeGreaterThan(20);
  expect(overAsked.length).toBeLessThan(20); // 2,881 entries, 400 an answer: 8 or so, not the 40 directories one by one

  // A directory the kernel was told of is the same one after its parent was forgotten and read again: the
  // kernel asks by the one it holds, and finds under it what a later answer brought for its path.
  const again = new ProjectionSource(f);
  const twice = new ProjectedTree(again.projection(), async (ask) => { if (ask.op !== "list") throw new Error("no reads here"); return Response.json(await again.list(ask.path, 400, ask.forgot, ask.walk)); }, join(dir, "cache", "many3"), 600);
  const allDir = (await twice.children(twice.root)).get("all")!;
  const first = new Map(await twice.children(allDir));
  for (const d of first.values()) {
    twice.known(d);
    twice.opened(d);
    for (const s of (await twice.children(d)).values()) {
      twice.known(s);
      twice.opened(s);
      await twice.children(s);
    }
  }
  expect(twice.stats.forgotten).toBeGreaterThan(20);
  const listsBefore = twice.stats.lists;
  // The second walk goes by the nodes the first one was handed, as the kernel does.
  for (const d of first.values()) {
    twice.opened(d);
    expect((await twice.children(allDir)).get(d.name)).toBe(d);
    for (const s of (await twice.children(d)).values()) {
      twice.opened(s);
      expect((await twice.children(s)).size).toBe(70);
    }
  }
  expect(twice.stats.lists - listsBefore).toBeLessThan(20);

  // The directories above where a walk is are never forgotten, however long ago they were read: the kernel
  // goes on asking for names in them, and a forgotten one would be read from the computer again each time.
  const lists = () => asked.filter((a) => a.op === "list").length;
  const all = (await tree.children(tree.root)).get("all")!;
  const walkAgain = lists();
  for (const d of top.values()) {
    tree.opened(d);
    for (const s of (await tree.children(d)).values()) {
      tree.opened(s);
      await tree.children(s);
      expect((all as unknown as { kids?: unknown }).kids).toBeDefined();
      expect((d as unknown as { kids?: unknown }).kids).toBeDefined();
    }
  }
  expect(lists() - walkAgain).toBeLessThan(15);

  expect(asked.filter((a) => a.op === "list").length).toBeLessThan(15);
});

test("a stretch of the machine agent's own work is not taken for a resume from pause", async () => {
  const { watchResume } = await import("../apps/machine/src/boot.ts");
  const busy = (ms: number) => {
    for (const end = performance.now() + ms; performance.now() < end; );
  };
  // The process worked through the gap (its processor time moved with the clock): no resume.
  const worked: number[] = [];
  const stopWorked = watchResume(() => 100, (gap) => worked.push(gap), 20, () => performance.now());
  await Bun.sleep(40);
  busy(300);
  await Bun.sleep(60);
  stopWorked();
  expect(worked).toEqual([]);
  // The same gap with no processor time spent in it (the machine was paused): a resume.
  const paused: number[] = [];
  const stopPaused = watchResume(() => 100, (gap) => paused.push(gap), 20, () => 0);
  await Bun.sleep(40);
  busy(300);
  await Bun.sleep(60);
  stopPaused();
  expect(paused.length).toBe(1);
  expect(paused[0]).toBeGreaterThan(200);
});

test("a parked machine agent sees its resume within one short tick, and the tick follows the state", async () => {
  const { watchResume } = await import("../apps/machine/src/boot.ts");
  const busy = (ms: number) => {
    for (const end = performance.now() + ms; performance.now() < end; );
  };
  // Parked (a pause is next): the tick is short, so a gap (the freeze) is seen soon after the process runs again.
  let parked = true;
  const seen: number[] = [];
  let ranAgain = 0;
  const stopParked = watchResume(
    () => 100,
    () => seen.push(performance.now() - ranAgain),
    () => (parked ? 20 : 250),
    () => 0,
  );
  await Bun.sleep(30);
  busy(300); // the freeze: no timer runs, no processor time counted
  ranAgain = performance.now();
  await Bun.sleep(80);
  expect(seen.length).toBe(1);
  expect(seen[0]).toBeLessThan(60); // seen within the parked tick, not the 250 ms one
  // Unparked, the tick goes back to the long one: a short gap of 150 ms is inside it, not a resume.
  parked = false;
  await Bun.sleep(30);
  busy(150);
  await Bun.sleep(300);
  stopParked();
  expect(seen.length).toBe(1);
});

test("an answer is filled in the order of the walk the machine sees: all of it depth first, or one level across", async () => {
  const f = join(dir, "walks");
  for (const top of ["a", "b", "c"]) for (const mid of ["x", "y"]) {
    mkdirSync(join(f, top, mid, "deep", "er"), { recursive: true });
    for (let k = 0; k < 5; k++) writeFileSync(join(f, top, mid, "deep", "er", `${k}.txt`), "x\n");
  }
  // A disk tells names in an order of its own: the walk goes in that one.
  const told = new ProjectionSource(f);
  const tops = (await told.list("", 3)).dirs[""]!.map((e) => e.n);
  const mids = (await told.list(tops[0]!, 2)).dirs[tops[0]!]!.map((e) => e.n);
  const [t0, t1, t2] = tops as [string, string, string];
  const [m0, m1] = mids as [string, string];
  const walked = async (walk: "deep" | "wide", path: string, budget: number) => {
    const src = new ProjectionSource(f);
    await src.list("", 3); // the folder itself: its three directories
    if (path.includes("/")) await src.list(path.split("/")[0]!, 2);
    return Object.keys((await src.list(path, budget, [], walk)).dirs);
  };
  // `find`: what is below the asked directory, then what the walk reaches after it. Nothing of the next one before this one is done.
  expect(await walked("deep", t0, 12)).toEqual([t0, `${t0}/${m0}`, `${t0}/${m0}/deep`, `${t0}/${m0}/deep/er`, `${t0}/${m1}`, `${t0}/${m1}/deep`]);
  // And on past the asked directory's end, into what comes after it and its parent.
  const on = await walked("deep", `${t0}/${m1}`, 14);
  expect(on.slice(0, 4)).toEqual([`${t0}/${m1}`, `${t0}/${m1}/deep`, `${t0}/${m1}/deep/er`, t1]);
  expect(on.filter((d) => d.startsWith(`${t0}/${m0}`))).toEqual([]);
  // `find -maxdepth 2`: the directories of the asked one's level, none of what is below them.
  expect(await walked("wide", t0, 1000)).toEqual([t0, t1, t2]);
  expect((await walked("wide", `${t0}/${m0}`, 1000)).length).toBe(8); // the other one beside it, then the two others and theirs
  expect((await walked("wide", `${t0}/${m0}`, 1000)).filter((d) => d.includes("deep"))).toEqual([]);

  // The answer after this one is put together before it is asked for: a walk that asks what it was expected to gets it as it is.
  const ahead = new ProjectionSource(f);
  await ahead.list("", 3);
  const first = Object.keys((await ahead.list(t0, 12, [], "deep")).dirs);
  const second = Object.keys((await ahead.list(`${t0}/${m1}/deep/er`, 12, [], "deep")).dirs);
  expect(ahead.stats.ready).toBe(1);
  expect(second[0]).toBe(`${t0}/${m1}/deep/er`);
  expect(second.filter((d) => first.includes(d))).toEqual([]);
  // One that asks something else gets that, and what was put together is not taken for sent.
  const other = Object.keys((await ahead.list(t2, 12, [], "deep")).dirs);
  expect(other[0]).toBe(t2);
  expect(ahead.stats.ready).toBe(1);

  // The machine's side: the order in which its file server sees directories opened says which walk it is.
  const src = new ProjectionSource(f);
  const tree = new ProjectedTree(src.projection(), async (ask) => Response.json(((await src.answer(ask)) as { json: ProjectionListing }).json), join(dir, "cache", "walks"));
  const kids = async (n: Parameters<typeof tree.children>[0]) => [...(await tree.children(n)).values()].filter((k) => k.t === "d");
  expect(tree.walk()).toBeUndefined();
  // Down and down again: deep.
  let at = tree.root;
  for (let i = 0; i < 4; i++) {
    tree.opened(at);
    at = (await kids(at))[0]!;
  }
  expect(tree.walk()).toBe("deep");
  // One level's directories one after another, each with directories in it left unopened: wide.
  for (let round = 0; round < 3; round++) for (const top of await kids(tree.root)) for (const mid of await kids(top)) tree.opened(mid);
  expect(tree.walk()).toBe("wide");
});
