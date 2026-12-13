import { afterAll, expect, test } from "bun:test";
import { mkdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { join } from "node:path";
import type { ProjectionChanges, ProjectionFetch } from "@cloud-ts/protocol/ext/folder";
import { serveNfs4 } from "../apps/machine/src/ext/projection-nfs4.ts";
import { type Fetcher, FRESH_MS, lowerMount, ProjectedTree, projectionTransport } from "../apps/machine/src/ext/projection.ts";
import type { CloudClient } from "../packages/client/src/index.ts";
import { ProjectionError, ProjectionSource, serveProjections } from "../packages/client/src/projection.ts";
import { tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// A projected folder stays the person's: what they change on their computer after the chat started shows on
// the machine. The computer watches the folder and names the directories that changed (`changes`); the
// machine's tree marks them, reads each again when it is next asked about (`only`), and the count the kernel
// compares moves, so the kernel's NFS client looks the names up again.
//
// The regression: a chat on a projected folder listed it once and never saw it change. A file made on the
// computer after the start never showed on the machine ("Nothing has changed since I last looked"): the
// kernel was told to keep every name and stat for a day, and the tree kept every listing for good.

const dir = tempReal("cloud-ts-projection-live-");
const sources: ProjectionSource[] = [];
afterAll(() => {
  for (const s of sources) s.stopWatching();
  removeDir(dir);
});

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
/** `f` again and again until it is true: a watch's events come a little after the change. */
async function until(f: () => boolean | Promise<boolean>, ms = 8000): Promise<boolean> {
  for (const end = Date.now() + ms; Date.now() < end; ) {
    if (await f()) return true;
    await sleep(40);
  }
  return false;
}

function made(name: string): { f: string; src: ProjectionSource } {
  const f = join(dir, name);
  mkdirSync(join(f, "src", "deep"), { recursive: true });
  mkdirSync(join(f, "other"), { recursive: true });
  writeFileSync(join(f, "a.txt"), "one\n");
  writeFileSync(join(f, "src", "b.txt"), "b\n");
  writeFileSync(join(f, "src", "deep", "c.txt"), "c\n");
  writeFileSync(join(f, "other", "o.txt"), "o\n");
  const src = new ProjectionSource(f);
  sources.push(src);
  return { f, src };
}

function treeOver(src: ProjectionSource, name: string) {
  const asked: ProjectionFetch[] = [];
  let down = false;
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    if (down) return Response.json({ code: "EIO" }, { status: 503 });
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

/** Ask what changed, as the file server does before a call, past the pause between two questions; the answer is waited for. */
async function freshen(tree: ProjectedTree) {
  await sleep(FRESH_MS + 20);
  await tree.fresh();
  await (tree as unknown as { polling: Promise<void> | null }).polling;
}
const text = async (tree: ProjectedTree, n: Parameters<ProjectedTree["read"]>[0]) => new TextDecoder().decode(await tree.read(n, 0, 1000));

test("the computer names the directories the machine was sent that changed since it last asked, and says so when it cannot", async () => {
  const { f, src } = made("journal");
  await src.list(""); // the machine has the folder, `src`, `src/deep` and `other`
  // The first question starts the watch: what changed before it is not known.
  const first = src.changes("");
  expect(first.all).toBe(true);
  expect(src.changes(first.at)).toEqual({ at: first.at, dirs: [] });
  await sleep(500); // the system's watch takes a moment to begin

  // A new file, an edit that keeps the directory's own time, and a delete: each names its directory.
  let at = first.at;
  const next = async (want: string[]) => {
    let got: ProjectionChanges = { at };
    const ok = await until(() => {
      got = src.changes(at);
      return want.every((d) => got.dirs?.includes(d));
    });
    expect([ok, got.all ?? false, want.filter((d) => !got.dirs?.includes(d))]).toEqual([true, false, []]);
    at = got.at;
  };
  writeFileSync(join(f, "src", "new.txt"), "new\n");
  await next(["src"]);
  writeFileSync(join(f, "src", "deep", "c.txt"), "changed\n");
  await next(["src/deep"]);
  rmSync(join(f, "a.txt"));
  await next([""]);
  // Asked with what it was given, the machine has it: it is not named twice.
  expect(src.changes(at).dirs).toEqual([]);

  // A directory the machine was never sent is not its to read again: nothing is named for it.
  mkdirSync(join(f, "src", "made"));
  await next(["src"]);
  writeFileSync(join(f, "src", "made", "x.txt"), "x\n");
  await sleep(600);
  expect(src.changes(at).dirs?.includes("src/made")).toBe(false);

  // A `since` of another process (this computer's bridge started again), or none: anything may have changed.
  expect(src.changes("other:5").all).toBe(true);
  expect(src.changes("nonsense").all).toBe(true);
  // Only the asked directory comes when it is read again, however much room there is.
  expect(Object.keys((await src.listOnly("src")).dirs)).toEqual(["src"]);
  expect((await src.listOnly("src")).dirs.src!.map((e) => e.n).sort()).toEqual(["b.txt", "deep", "made", "new.txt"]);
}, 60_000);

test("a file made, edited, renamed or deleted on the computer after the start shows on the machine; a directory nobody changed is not read again", async () => {
  const { f, src } = made("tree");
  const { tree, asked, setDown } = treeOver(src, "tree");
  const top = await tree.children(tree.root);
  const srcDir = top.get("src")!;
  const b = (await tree.children(srcDir)).get("b.txt")!;
  expect(await text(tree, b)).toBe("b\n");
  await freshen(tree); // the watch begins
  await tree.children(tree.root);
  await tree.children(srcDir);
  const lists = () => asked.filter((a) => a.op === "list").length;
  const settled = lists();

  // Nothing changed: the tree answers from what it holds, and asks the computer for no listing.
  await freshen(tree);
  expect([...(await tree.children(srcDir)).keys()].sort()).toEqual(["b.txt", "deep"]);
  expect(lists()).toBe(settled);

  // A new file, and an edit of one whose bytes the machine holds.
  writeFileSync(join(f, "src", "new.txt"), "made on the computer\n");
  writeFileSync(join(f, "src", "b.txt"), "b, edited on the computer\n");
  const rev = srcDir.rev ?? 0;
  expect(
    await until(async () => {
      await freshen(tree);
      return (await tree.children(srcDir)).has("new.txt");
    }),
  ).toBe(true);
  const now = await tree.children(srcDir);
  // The directory's count moved (the kernel looks its names up again); the edited file is the same node, with its size now.
  expect((srcDir.rev ?? 0) > rev).toBe(true);
  expect(now.get("b.txt")).toBe(b);
  expect(b.size).toBe("b, edited on the computer\n".length);
  expect((b.rev ?? 0) > 0).toBe(true);
  expect(await text(tree, b)).toBe("b, edited on the computer\n");
  expect(await text(tree, now.get("new.txt")!)).toBe("made on the computer\n");
  // Only `src` was read again, alone: not the folder, not what is beside it.
  expect(asked.filter((a) => a.op === "list").slice(settled)).toEqual([{ op: "list", path: "src", only: true }]);

  // A rename is the old name gone and the new one there; a delete is gone, with what was below it.
  const deep = now.get("deep")!;
  const c = (await tree.children(deep)).get("c.txt")!;
  renameSync(join(f, "src", "b.txt"), join(f, "src", "renamed.txt"));
  rmSync(join(f, "src", "deep"), { recursive: true });
  expect(
    await until(async () => {
      await freshen(tree);
      const k = await tree.children(srcDir);
      return k.has("renamed.txt") && !k.has("deep") && !k.has("b.txt");
    }),
  ).toBe(true);
  expect([...(await tree.children(srcDir)).keys()].sort()).toEqual(["new.txt", "renamed.txt"]);
  expect([b.gone, deep.gone, c.gone]).toEqual([true, true, true]);
  expect(await tree.current(c)).toBe(false);
  expect(await tree.current((await tree.children(srcDir)).get("renamed.txt")!)).toBe(true);

  // The computer goes away: what is held still lists, nothing waits for it, and what changed meanwhile shows when it is back.
  setDown(true);
  await freshen(tree);
  writeFileSync(join(f, "other", "while-away.txt"), "x\n");
  const t0 = performance.now();
  expect(tree.fresh()).toBeUndefined();
  expect([...(await tree.children(top.get("other")!)).keys()]).toEqual(["o.txt"]);
  expect(performance.now() - t0 < 500).toBe(true);
  setDown(false);
}, 60_000);

test("a control plane or a computer that does not know the question changes nothing: the folder reads as it did", async () => {
  const { src } = made("old");
  const asked: string[] = [];
  const tree = new ProjectedTree(
    src.projection(),
    async (ask) => {
      asked.push(ask.op);
      if (ask.op === "changes") return Response.json({ error: "bad fetch", code: "EIO" }, { status: 400 });
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    },
    join(dir, "cache", "old"),
  );
  await tree.children(tree.root);
  await tree.fresh();
  await sleep(FRESH_MS + 20);
  // Asked once, then left alone for minutes: no call waits, and no listing is read again.
  expect(tree.fresh()).toBeUndefined();
  expect(asked.filter((a) => a === "changes").length).toBe(1);
  expect([...(await tree.children(tree.root)).keys()].sort()).toEqual(["a.txt", "other", "src"]);
});

test("the computer says so when something changed in what the machine was sent: a burst is not a word for every event, and nothing is said for what it was not sent", async () => {
  const { f } = made("tell");
  const sentOut: { type: string; body: unknown }[] = [];
  const client = { live: () => ({ send: (m: { type: string; body: unknown }) => sentOut.push(m), close() {} }) } as unknown as CloudClient;
  const server = serveProjections(client, { tellMs: 500, refreshMs: 60_000 });
  try {
    const src = server.add("fd_tell_0001", f);
    sources.push(src);
    await src.list("");
    await sleep(500); // the system's watch takes a moment to begin
    // A folder served by a process that just began says so once: its machine may have stopped asking while nobody
    // answered for it (`cloud serve` begun after the start, the app opened again), and asks now.
    expect(await until(() => sentOut.filter((m) => m.type === "changed").length === 1)).toBe(true);
    expect(sentOut.findIndex((m) => m.type === "serve")).toBeLessThan(sentOut.findIndex((m) => m.type === "changed"));
    const before = sentOut.length;
    const told = () => sentOut.slice(before).filter((m) => m.type === "changed");
    // A save is several events (a temporary file, a rename): the machine is told once.
    writeFileSync(join(f, "src", "x.tmp"), "x\n");
    renameSync(join(f, "src", "x.tmp"), join(f, "src", "x.txt"));
    expect(await until(() => told().length >= 1)).toBe(true);
    await sleep(800);
    // The system may report one save in two rounds; never once for every event.
    expect(told().length <= 2).toBe(true);
    expect(told()[0]!.body).toEqual({ ids: ["fd_tell_0001"] });
    const burst = told().length;
    // What changes in a directory the machine was never sent is nothing to it.
    mkdirSync(join(f, "src", "unsent"));
    expect(await until(() => told().length > burst)).toBe(true); // the directory itself came, in `src`
    await sleep(800);
    const n = told().length;
    writeFileSync(join(f, "src", "unsent", "y.txt"), "y\n");
    await sleep(1200);
    expect(told().length).toBe(n);
  } finally {
    server.stop();
  }
}, 60_000);

test("told that something changed, the machine asks at once; a question from before it slept is not waited for", async () => {
  const { f, src } = made("asknow");
  let hang = false;
  let asks = 0;
  const tree = new ProjectedTree(
    src.projection(),
    async (ask) => {
      if (ask.op === "changes") {
        asks++;
        if (hang) return new Promise<Response>(() => {}); // the machine slept with this one on its way
      }
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    },
    join(dir, "cache", "asknow"),
  );
  let changed = 0;
  tree.onChanged = () => changed++;
  const top = await tree.children(tree.root);
  await tree.askNow(); // the watch begins: anything may have changed, so what is held is marked
  await tree.children(tree.root);
  const before = changed;
  await sleep(500);
  writeFileSync(join(f, "pushed.txt"), "p\n");
  // No pause between two questions applies: it was told.
  expect(
    await until(async () => {
      await tree.askNow();
      return (await tree.children(tree.root)).has("pushed.txt");
    }),
  ).toBe(true);
  expect(changed > before).toBe(true);
  expect(top.has("pushed.txt")).toBe(false); // the listing held before is not the one answered from now
  // A question that will never be answered (asked before the machine slept) does not hold the next one back.
  hang = true;
  void tree.askNow();
  await sleep(50);
  hang = false;
  const n = asks;
  writeFileSync(join(f, "after-wake.txt"), "w\n");
  await sleep(500);
  await tree.askNow(true);
  expect(asks).toBe(n + 1);
  expect((await tree.children(tree.root)).has("after-wake.txt")).toBe(true);
}, 60_000);

// ---- the kernel's side: what its NFS client compares ----

class X {
  private parts: Buffer[] = [];
  u32(n: number) {
    const b = Buffer.alloc(4);
    b.writeUInt32BE(n >>> 0);
    this.parts.push(b);
    return this;
  }
  opaque(d: Uint8Array | string) {
    const b = Buffer.from(d);
    this.u32(b.length);
    this.parts.push(b, Buffer.alloc((4 - (b.length % 4)) % 4));
    return this;
  }
  fixed(d: Uint8Array) {
    this.parts.push(Buffer.from(d));
    return this;
  }
  done() {
    return Buffer.concat(this.parts);
  }
}

/** One COMPOUND to the file server: the reply past the RPC header, at the compound's status. */
async function compound(port: number, ops: Buffer[]): Promise<Buffer> {
  const sock = connect(port, "127.0.0.1");
  await new Promise<void>((res, rej) => sock.once("connect", res).once("error", rej));
  const body = new X().opaque("t").u32(0).u32(ops.length);
  for (const o of ops) body.fixed(o);
  const msg = new X().u32(7).u32(0).u32(2).u32(100003).u32(4).u32(1).u32(1).opaque(new X().u32(0).opaque("m").u32(0).u32(0).u32(0).done()).u32(0).u32(0).fixed(body.done()).done(); // prettier-ignore
  const mark = Buffer.alloc(4);
  mark.writeUInt32BE((0x80000000 | msg.length) >>> 0);
  sock.write(Buffer.concat([mark, msg]));
  let inbox = Buffer.alloc(0);
  const reply = await new Promise<Buffer>((res) =>
    sock.on("data", (d) => {
      inbox = Buffer.concat([inbox, d as Buffer]);
      if (inbox.length >= 4 && inbox.length >= 4 + (inbox.readUInt32BE(0) & 0x7fffffff)) res(inbox.subarray(4));
    }),
  );
  sock.destroy();
  return reply.subarray(24); // xid, reply, accepted, verifier (2), success
}
const PUTROOTFH = new X().u32(24).done();
const GETFH = new X().u32(10).done();
const lookup = (name: string) => new X().u32(15).opaque(name).done();
const putfh = (fh: Uint8Array) => new X().u32(22).opaque(fh).done();
/** GETATTR of `change` (attribute 3) alone. */
const GETCHANGE = new X().u32(9).u32(1).u32(1 << 3).done();

/** The `change` of the node the compound ends at, as two words; or the status it failed with. */
async function changeOf(port: number, ...ops: Buffer[]): Promise<string> {
  const r = await compound(port, [...ops, GETCHANGE]);
  const status = r.readUInt32BE(0);
  if (status !== 0) return `status ${status}`;
  // status, tag ("t" padded), count, then [op, status] for each op, then the bitmap (3 words) and the opaque's length.
  const at = 4 + 8 + 4 + 8 * ops.length + 8 + 12 + 4;
  return `${r.readUInt32BE(at)}:${r.readUInt32BE(at + 4)}`;
}

test("over NFS the kernel is told a directory changed, finds the new name, and a handle to a deleted file is stale", async () => {
  const { f, src } = made("nfs");
  const { tree } = treeOver(src, "nfs");
  const server = serveNfs4(tree, { uid: 1000, gid: 1000 }, { anyPort: true });
  try {
    const before = await changeOf(server.port, PUTROOTFH, lookup("src"));
    // The kernel holds a handle to a file that is about to go.
    const r = await compound(server.port, [PUTROOTFH, lookup("src"), lookup("b.txt"), GETFH]);
    expect(r.readUInt32BE(0)).toBe(0);
    const at = 4 + 8 + 4 + 8 * 3 + 8;
    const fh = r.subarray(at + 4, at + 4 + r.readUInt32BE(at));
    expect(await changeOf(server.port, putfh(fh))).toMatch(/^\d+:\d+$/);
    await sleep(FRESH_MS + 20);
    await changeOf(server.port, PUTROOTFH); // the watch begins with this call
    const settled = await changeOf(server.port, PUTROOTFH, lookup("src"));

    // Nothing changed: the same answer, so the kernel keeps what it holds.
    await sleep(FRESH_MS + 20);
    expect(await changeOf(server.port, PUTROOTFH, lookup("src"))).toBe(settled);

    writeFileSync(join(f, "src", "new.txt"), "new\n");
    rmSync(join(f, "src", "b.txt"));
    // The kernel asks about the directory again every second: the call itself asks the computer what changed.
    expect(
      await until(async () => {
        await sleep(FRESH_MS + 20);
        return (await changeOf(server.port, PUTROOTFH, lookup("src"))) !== settled;
      }),
    ).toBe(true);
    expect(before).toMatch(/^\d+:\d+$/);
    // It looks the names up again: the new one is there, the deleted one is not, and the old handle is stale (70).
    expect(await changeOf(server.port, PUTROOTFH, lookup("src"), lookup("new.txt"))).toMatch(/^\d+:\d+$/);
    expect(await changeOf(server.port, PUTROOTFH, lookup("src"), lookup("b.txt"))).toBe("status 2");
    expect(await changeOf(server.port, putfh(fh))).toBe("status 70");
  } finally {
    server.stop();
  }
}, 60_000);

test("the kernel asks about a directory again after a second, and NFSv4 is the mount where the kernel has it", () => {
  const opts = lowerMount("nfs4", { sock: "", port: 2049 }, "/lower").at(-3)!.split(",");
  expect(opts).toContain("acdirmin=1");
  expect(opts).toContain("acdirmax=1");
  // A day of keeping every name and stat is what hid the computer's changes.
  expect(opts.some((o) => o.startsWith("actimeo="))).toBe(false);
  expect(opts).not.toContain("nocto");
  const both = "nodev\tnfs4\nnodev\t9p\nnodev\toverlay\n";
  expect(projectionTransport(both, {})).toBe("nfs4");
  expect(projectionTransport("nodev\t9p\n", {})).toBe("9p");
  expect(projectionTransport(both, { CLOUD_TS_PROJECTION_TRANSPORT: "9p" })).toBe("9p");
});
