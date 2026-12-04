import { afterAll, beforeAll, expect, test } from "bun:test";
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
import { start } from "../server/control/src/main.ts";
import { git, tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// A folder too big to copy, projected: what the person's computer serves (and refuses), what
// the machine keeps, the 9p server the kernel mounts, and the control plane's relay between
// them. The mount itself needs Linux and root: server/e2e (a real VM) covers it.

const dir = tempReal("cloud-ts-projection-");
let app: Awaited<ReturnType<typeof start>>;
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
  const l = await src.list("");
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
  // What was sent is not sent twice.
  expect(Object.keys((await src.list("src/b")).dirs)).toEqual(["src/b"]);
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
    async (ask) => {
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
