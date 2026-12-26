import { afterAll, beforeAll, expect, test } from "bun:test";
import { existsSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { FsEntry, FsListed, FsWatchBatch } from "@cloud-ts/protocol/ext/index";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

const dataDir = tempDir("test-fs");
let app: Awaited<ReturnType<typeof start>>;
let machineId: string;
let home: string;

beforeAll(async () => {
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  const m = await app.control.createMachine({ size: "sm" });
  machineId = m.id;
  await app.control.waitLink(m.id);
  home = ((await get("stat", "~")) as FsEntry).path;
});
afterAll(() => {
  app.stop();
  removeDir(dataDir);
});

const files = (op: string, path?: string, extra = "") =>
  `${app.url}/v1/machines/${machineId}/files/${op}${path === undefined ? "" : `?path=${encodeURIComponent(path)}${extra}`}`;
const get = (op: string, path: string) => fetch(files(op, path)).then((r) => r.json());
const post = (op: string, body: object) => fetch(files(op), { method: "POST", body: JSON.stringify(body) });
const put = (path: string, body: BodyInit, extra = "") => fetch(files("content", path, extra), { method: "PUT", body });

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

test("mkdir, write, list, stat, read, rename, delete", async () => {
  expect((await post("mkdir", { path: "work/a/b" })).status).toBe(200);
  const w = (await put("work/a/hello.txt", "hello files\n").then((r) => r.json())) as { ok: boolean; size: number };
  expect(w).toMatchObject({ ok: true, size: 12 });
  const l = (await get("list", "work/a")) as FsListed;
  expect(l.entries.map((e) => [e.name, e.type])).toEqual([
    ["b", "dir"],
    ["hello.txt", "file"],
  ]);
  expect(l.path).toBe(join(home, "work/a"));
  const st = (await get("stat", "~/work/a/hello.txt")) as FsEntry;
  expect(st).toMatchObject({ name: "hello.txt", type: "file", size: 12 });
  expect(await fetch(files("content", "work/a/hello.txt")).then((r) => r.text())).toBe("hello files\n");
  // An absolute path inside the home works the same.
  expect(await fetch(files("content", join(home, "work/a/hello.txt"))).then((r) => r.text())).toBe("hello files\n");

  expect((await post("rename", { from: "work/a/hello.txt", to: "work/a/b/moved.txt" })).status).toBe(200);
  expect((await fetch(files("stat", "work/a/hello.txt"))).status).toBe(404);
  await put("work/a/other.txt", "x");
  expect((await post("rename", { from: "work/a/other.txt", to: "work/a/b/moved.txt" })).status).toBe(400); // no silent overwrite
  expect((await post("rename", { from: "work/a/other.txt", to: "work/a/b/moved.txt", overwrite: true })).status).toBe(200);

  expect((await post("delete", { path: "work/a" })).status).toBe(400); // not empty, not recursive
  expect((await post("delete", { path: "work/a", recursive: true })).status).toBe(200);
  expect(((await get("list", "work")) as FsListed).entries).toEqual([]);
});

test("contents are binary safe, with ranges, append and a download name", async () => {
  const bytes = new Uint8Array(70_000).map((_, i) => (i * 31 + 7) & 0xff);
  await put("bin/data.bin", bytes, "&mkdirs=1");
  const r = await fetch(files("content", "bin/data.bin", "&download=1"));
  expect(r.headers.get("x-file-size")).toBe("70000");
  expect(r.headers.get("content-disposition")).toContain("data.bin");
  expect(new Uint8Array(await r.arrayBuffer())).toEqual(bytes);
  const part = await fetch(files("content", "bin/data.bin"), { headers: { range: "bytes=65530-65545" } });
  expect(part.status).toBe(206);
  expect(part.headers.get("content-range")).toBe("bytes 65530-65545/70000");
  expect(new Uint8Array(await part.arrayBuffer())).toEqual(bytes.slice(65530, 65546));
  await put("bin/data.bin", new Uint8Array([1, 2, 3]), "&append=1");
  const tail = await fetch(files("content", "bin/data.bin", "&offset=69999"));
  expect(new Uint8Array(await tail.arrayBuffer())).toEqual(new Uint8Array([bytes[69999]!, 1, 2, 3]));
});

/**
 * Bytes this process holds: the client and the control plane at once. Collected first, because what was dropped but not
 * collected yet depends on the test files that ran before this one, in the same process.
 */
const held = () => {
  Bun.gc(true);
  return process.memoryUsage().rss; // `arrayBuffers` does not count a body's buffer
};

test("a large file streams up and down intact, in bounded memory", async () => {
  const size = 96 << 20;
  const chunk = new Uint8Array(1 << 20);
  const up = new Bun.CryptoHasher("sha256");
  let sent = 0;
  const before = held();
  let peakUp = 0;
  const body = new ReadableStream<Uint8Array>({
    pull(c) {
      if (sent % (8 << 20) === 0) peakUp = Math.max(peakUp, held() - before);
      if (sent >= size) return c.close();
      const b = chunk.map((_, i) => (i + sent / chunk.length) & 0xff);
      up.update(b);
      sent += b.length;
      c.enqueue(b);
    },
  });
  const w = (await put("big/blob.bin", body, "&mkdirs=1").then((r) => r.json())) as { size: number };
  expect(w.size).toBe(size);
  const down = new Bun.CryptoHasher("sha256");
  let got = 0;
  let looked = 0;
  let peakDown = 0;
  const r = await fetch(files("content", "big/blob.bin"));
  for await (const c of r.body as unknown as AsyncIterable<Uint8Array>) {
    down.update(c);
    got += c.length;
    if (got - looked < 8 << 20) continue;
    looked = got;
    peakDown = Math.max(peakDown, held() - before);
  }
  expect(got).toBe(size);
  expect(down.digest("hex")).toBe(up.digest("hex"));
  // A buffered copy would be 96 MiB.
  expect(peakUp).toBeLessThan(32 << 20);
  expect(peakDown).toBeLessThan(32 << 20);
  // No temp file is left next to it.
  expect(readdirSync(join(home, "big"))).toEqual(["blob.bin"]);
}, 60_000);

test("a slow download holds the machine back instead of buffering the file", async () => {
  const before = held();
  const r = await fetch(files("content", "big/blob.bin"));
  const reader = r.body!.getReader();
  await reader.read();
  await Bun.sleep(700);
  // Nothing is pulled, so the control plane's stream holds a window or two, not 96 MiB.
  expect(held() - before).toBeLessThan(32 << 20);
  await reader.cancel();
});

test("an upload that is cut off leaves no file and no temp file", async () => {
  await post("mkdir", { path: "cut" });
  let n = 0;
  const body = new ReadableStream<Uint8Array>({
    async pull(c) {
      if (n++ < 3) return c.enqueue(new Uint8Array(1 << 16));
      await Bun.sleep(50);
      c.error(new Error("network gone"));
    },
  });
  const r = await put("cut/partial.bin", body).catch((e) => e as Error);
  expect(r instanceof Error || r.status >= 400).toBe(true);
  await until(() => readdirSync(join(home, "cut")).length === 0);
});

test("paths cannot leave the machine's file root", async () => {
  writeFileSync(join(dataDir, "outside.txt"), "secret");
  for (const p of ["../../outside.txt", "work/../../../outside.txt", join(dataDir, "outside.txt"), "/etc/passwd", "~/../../outside.txt"]) {
    const r = await fetch(files("content", p));
    expect([p, r.status]).toEqual([p, 403]);
    expect((await put(p, "overwritten")).status).toBe(403);
    expect((await post("delete", { path: p })).status).toBe(403);
    expect((await post("rename", { from: "bin/data.bin", to: p })).status).toBe(403);
  }
  // A symlink that points outside is not a way out, for reads, writes or listings.
  const ln = await app.control.exec(machineId, ["/bin/ln", "-s", dataDir, "escape"]);
  expect(ln.code).toBe(0);
  expect((await fetch(files("content", "escape/outside.txt"))).status).toBe(403);
  expect((await fetch(files("list", "escape"))).status).toBe(403);
  expect((await put("escape/planted.txt", "x")).status).toBe(403);
  expect(existsSync(join(dataDir, "planted.txt"))).toBe(false);
  expect(await Bun.file(join(dataDir, "outside.txt")).text()).toBe("secret");
  // Deleting the link removes the link, not what it points to.
  expect(((await get("stat", "escape")) as FsEntry).type).toBe("symlink");
  expect((await post("delete", { path: "escape", recursive: true })).status).toBe(200);
  expect(existsSync(join(dataDir, "outside.txt"))).toBe(true);
  expect((await post("delete", { path: "~" })).status).toBe(403);
});

test("the watcher streams create, modify and delete events", async () => {
  await post("mkdir", { path: "watched/deep" });
  const ac = new AbortController();
  const r = await fetch(files("watch", "watched", "&recursive=1"), { signal: ac.signal });
  expect(r.headers.get("content-type")).toBe("text/event-stream");
  const seen: string[] = [];
  void (async () => {
    const dec = new TextDecoder();
    let buf = "";
    try {
      for await (const c of r.body as unknown as AsyncIterable<Uint8Array>) {
        buf += dec.decode(c, { stream: true });
        const parts = buf.split("\n\n");
        buf = parts.pop()!;
        for (const p of parts)
          if (p.startsWith("data: "))
            for (const e of (JSON.parse(p.slice(6)) as FsWatchBatch).events) seen.push(`${e.kind} ${e.path.slice(home.length + 1)}`);
      }
    } catch {}
  })();
  await Bun.sleep(150); // the watcher is armed
  await put("watched/deep/new.txt", "one");
  await until(() => seen.includes("create watched/deep/new.txt"));
  await put("watched/deep/new.txt", "two", "&append=1");
  await until(() => seen.includes("modify watched/deep/new.txt"));
  await post("delete", { path: "watched/deep/new.txt" });
  await until(() => seen.includes("delete watched/deep/new.txt"));
  expect(seen.some((s) => s.includes(".part"))).toBe(false); // upload temp files are not reported
  ac.abort();
});

test("a machine of another team is not found", async () => {
  app.control.updateMachine(machineId, { teamId: "someone-else" });
  try {
    expect((await fetch(files("list", "~"))).status).toBe(404);
    expect((await put("x.txt", "x")).status).toBe(404);
  } finally {
    app.control.updateMachine(machineId, { teamId: null });
  }
});
