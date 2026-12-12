import { afterAll, beforeAll, expect, test } from "bun:test";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The web app as a production server serves it: the code-split build, with a first load small
// enough to paint at once.

let app: Awaited<ReturnType<typeof start>>;
const dataDir = tempDir("web-server");

beforeAll(async () => {
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
});
afterAll(() => {
  app.stop();
  removeDir(dataDir);
});

const get = (path: string, headers: Record<string, string> = {}) => fetch(`${app.url}${path}`, { headers });

test("production mode serves the code-split build: a page shell that is revalidated, hashed chunks cached for good, gzip", async () => {
  const page = await get("/");
  expect(page.status).toBe(200);
  expect(page.headers.get("content-type")).toContain("text/html");
  expect(page.headers.get("cache-control")).toBe("no-cache");
  const html = await page.text();
  expect(html).not.toContain("bun-dev-server");
  const entry = /<script type="module"[^>]* src="(\/_app\/[\w.-]+\.js)"/.exec(html)?.[1];
  const css = /<link rel="stylesheet"[^>]* href="(\/_app\/[\w.-]+\.css)"/.exec(html)?.[1];
  expect(entry).toBeString();
  expect(css).toBeString();

  // Every page address gets the same shell; an unknown API path does not.
  for (const path of ["/app/machines", "/app/settings/team", "/app/sign-in"]) expect(await (await get(path)).text()).toBe(html);
  // A thread's address also names the chat view's chunk, so it is fetched with the entry.
  const chatPage = await (await get("/t/th_1")).text();
  const names = (h: string) => [...h.matchAll(/<link rel="modulepreload"[^>]* href="([^"]+)"/g)].map((m) => m[1]!);
  const chat = names(chatPage).filter((p) => !names(html).includes(p));
  expect(chat.length).toBeGreaterThan(0);
  expect((await Promise.all(chat.map(async (p) => (await get(p)).text()))).some((c) => c.includes("cloud-ts:history-paint"))).toBe(true);
  expect((await get("/v1/nope")).status).toBe(404);
  expect((await get("/_app/chunk-nope.js")).status).toBe(404);

  const js = await get(entry!, { "accept-encoding": "gzip" });
  expect(js.status).toBe(200);
  expect(js.headers.get("cache-control")).toContain("immutable");
  expect(js.headers.get("content-encoding")).toBe("gzip");
  const code = await js.text();
  // The other pages and the terminal emulator are chunks of their own, loaded when opened.
  expect(code).toContain("import(");
  expect(code).not.toContain("xterm");
  const plain = await get(entry!, { "accept-encoding": "identity" });
  expect(plain.headers.get("content-encoding")).toBeNull();
  expect(await plain.text()).toBe(code);

  // The first load's budget: the entry and what it imports at once, gzipped.
  const preloads = [...html.matchAll(/<link rel="modulepreload"[^>]* href="([^"]+)"/g)].map((m) => m[1]!);
  let wire = 0;
  for (const p of [entry!, css!, ...preloads]) {
    const r = await fetch(`${app.url}${p}`, { headers: { "accept-encoding": "gzip" }, decompress: false } as RequestInit);
    expect(r.status).toBe(200);
    wire += (await r.arrayBuffer()).byteLength;
  }
  expect(wire).toBeLessThan(110_000);
});
