// Which launches and dev servers share the run's (support/sharedServers.ts): only the plain ones, so a file with
// its own flags, config or remote-unsafe features keeps its own, and a run without the broker changes nothing.
import { describe, expect, test } from "bun:test";
import { EventEmitter } from "node:events";
import { createServer as createHttpServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { ViteDevServer } from "vite";
import {
  SHARED_CONTROL,
  shareBrowserLaunches,
  shareableLaunch,
  shareableVite,
  sharedCreateServer,
  sharedServersUrl,
  sharesFromSource,
  viteStandIn,
} from "./support/sharedServers";
import { startSharedServersBroker, type PooledBrowser } from "./support/sharedServers.serve";
import { createSharedViteControlPlugin } from "./support/sharedServers.vite";
import { warmViteServer } from "./support/warmDevServer";

describe("shared servers", () => {
  test("only a plain headless launch connects to the run's browser", () => {
    expect(shareableLaunch(undefined)).toBe(true);
    expect(shareableLaunch({ headless: true })).toBe(true);
    expect(shareableLaunch({ headless: true, timeout: 30_000 })).toBe(true);
    expect(shareableLaunch({ headless: false })).toBe(false);
    // frames120.ts's BeginFrame control and every other flag keep a browser of their own.
    expect(shareableLaunch({ headless: true, args: ["--enable-begin-frame-control"] })).toBe(false);
    expect(shareableLaunch({ headless: true, ignoreDefaultArgs: ["--hide-scrollbars"] })).toBe(false);
    expect(shareableLaunch({ channel: "chrome", headless: true })).toBe(false);
    expect(shareableLaunch({ executablePath: "/x/Chromium" })).toBe(false);
  });

  test("only a config file's own server is shared, keyed by config, root, mode and host", () => {
    const server = { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } };
    expect(shareableVite({ configFile: "/w/vite.config.acpmux-pane.mjs", server, logLevel: "error" })).toEqual({
      configFile: "/w/vite.config.acpmux-pane.mjs",
      host: "127.0.0.1",
    });
    expect(shareableVite({ configFile: "/w/c.mjs", root: "/w/r", mode: "development", server })).toEqual({
      configFile: "/w/c.mjs",
      root: "/w/r",
      mode: "development",
      host: "127.0.0.1",
    });
    expect(shareableVite({ configFile: "/w/c.mjs", define: { X: "1" }, server })).toBeNull();
    expect(shareableVite({ configFile: "/w/c.mjs", plugins: [], server })).toBeNull();
    expect(shareableVite({ configFile: "/w/c.mjs", cacheDir: "/tmp/c", server })).toBeNull();
    expect(shareableVite({ configFile: false, server })).toBeNull();
    expect(shareableVite({ configFile: "/w/c.mjs", server: { ...server, port: 5173 } })).toBeNull();
    expect(shareableVite({ configFile: "/w/c.mjs", server: { ...server, host: "0.0.0.0" } })).toBeNull();
    expect(shareableVite({ configFile: "/w/c.mjs", server: { ...server, proxy: {} } })).toBeNull();
  });

  test("a file that needs what a connected browser lacks keeps its own", () => {
    expect(sharesFromSource("await chromium.launch({ headless: true })")).toEqual({ browser: true, vite: true });
    expect(sharesFromSource("const page = await context.newPage(); page.video()!.path()").browser).toBe(false);
    expect(sharesFromSource("newContext({ recordVideo: { dir } })").browser).toBe(false);
    expect(sharesFromSource("await input.setInputFiles(paths)").browser).toBe(false);
    expect(sharesFromSource("await browser.newBrowserCDPSession()").browser).toBe(false);
    expect(sharesFromSource('import { frames120 } from "./support/frames120"').browser).toBe(false);
    expect(sharesFromSource("// cmux-web-test-own-browser").browser).toBe(false);
    expect(sharesFromSource("// cmux-web-test-own-vite")).toEqual({ browser: true, vite: false });
  });

  test("without the runner's broker nothing is shared", () => {
    expect(sharedServersUrl({})).toBeNull();
    expect(sharedServersUrl({ CMUX_WEB_TEST_SHARED_SERVERS: "0" })).toBeNull();
    expect(sharedServersUrl({ CMUX_WEB_TEST_SHARED_SERVERS: "http://127.0.0.1:4100/" })).toBe("http://127.0.0.1:4100");
  });

  test("a server a file may not share is its own; the stand-in names the way out of what it lacks", async () => {
    const own = { own: true };
    const createServer = sharedCreateServer(async (_options?: never) => own, "http://127.0.0.1:1");
    expect(await createServer({ configFile: "/w/c.mjs", define: {} } as never)).toBe(own);
    const standIn = viteStandIn({ address: "127.0.0.1", family: "IPv4", port: 4321 }, { configFile: "/w/c.mjs" });
    expect(await (standIn.listen as () => Promise<unknown>)()).toBe(standIn);
    expect((standIn.httpServer as { address: () => { port: number } }).address().port).toBe(4321);
    expect(() => standIn.moduleGraph).toThrow(/cmux-web-test-own-vite/);
    // close() gives the server back to its pool, once.
    let given = 0;
    const lent = viteStandIn(
      { address: "127.0.0.1", family: "IPv4", port: 4321 },
      { configFile: "/w/c.mjs" },
      0,
      async () => {
        given++;
      },
    );
    await (lent.close as () => Promise<void>)();
    await (lent.close as () => Promise<void>)();
    expect(given).toBe(1);
  });

  test("the broker answers and stops with its runner", async () => {
    const broker = Bun.spawn([process.execPath, "test/support/sharedServers.serve.ts"], {
      cwd: `${import.meta.dir}/..`,
      stdout: "pipe",
      stderr: "inherit",
    });
    try {
      const reader = broker.stdout.getReader();
      let out = "";
      while (!out.includes("\n")) {
        const { value, done } = await reader.read();
        if (done) break;
        out += new TextDecoder().decode(value);
      }
      const url = sharedServersUrl({ CMUX_WEB_TEST_SHARED_SERVERS: out.trim().split("=")[1] });
      expect(url).toMatch(/^http:\/\/127\.0\.0\.1:\d+$/);
      const stats = (await (await fetch(`${url}/stats`)).json()) as {
        chromium: { asks: number; started: number };
        webkit: { asks: number; started: number };
        lent: number;
      };
      expect(stats).toMatchObject({
        chromium: { asks: 0, started: 0 },
        webkit: { asks: 0, started: 0 },
        lent: 0,
      });
    } finally {
      broker.kill("SIGTERM");
      expect(await broker.exited).toBe(0);
    }
  }, 30_000);

  test("/webkit pools servers and evicts closed or failed BrowserServers", async () => {
    const webkitServers: (EventEmitter & PooledBrowser & { closed: boolean })[] = [];
    let chromiumAttempts = 0;
    const broker = startSharedServersBroker({
      reaperIntervalMs: 60_000,
      launchWebkit: async () => {
        const id = webkitServers.length + 1;
        const emitter = Object.assign(new EventEmitter(), {
          closed: false,
          wsEndpoint: () => `ws://127.0.0.1/webkit/${id}`,
          close: async () => {
            emitter.closed = true;
            emitter.emit("close");
          },
        });
        webkitServers.push(emitter);
        return emitter;
      },
      launchChromium: async () => {
        chromiumAttempts++;
        if (chromiumAttempts === 1) throw new Error("launch boom");
        const emitter = Object.assign(new EventEmitter(), {
          wsEndpoint: () => `ws://127.0.0.1/chromium/${chromiumAttempts}`,
          close: async () => {
            emitter.emit("close");
          },
        });
        return emitter;
      },
    });
    try {
      const post = async <T>(route: string, body: Record<string, unknown> = {}) => {
        const response = await fetch(`${broker.url}${route}`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ pid: process.pid, ...body }),
        });
        return { status: response.status, json: (await response.json()) as T };
      };

      const first = await post<{ wsEndpoint: string; lease: string }>("/webkit");
      expect(first.status).toBe(200);
      expect(first.json.wsEndpoint).toBe("ws://127.0.0.1/webkit/1");

      const second = await post<{ wsEndpoint: string; lease: string }>("/webkit");
      expect(second.json.wsEndpoint).toBe("ws://127.0.0.1/webkit/2");

      // Releasing returns server #1 to idle and the next ask reuses it.
      await post("/release", { lease: first.json.lease });
      const reused = await post<{ wsEndpoint: string; lease: string }>("/webkit");
      expect(reused.json.wsEndpoint).toBe("ws://127.0.0.1/webkit/1");

      // A BrowserServer that emits "close" is evicted from pool and leases.
      webkitServers[0]!.emit("close");
      const fresh = await post<{ wsEndpoint: string; lease: string }>("/webkit");
      expect(fresh.json.wsEndpoint).toBe("ws://127.0.0.1/webkit/3");

      // A failed launchServer drops its member so a later ask launches cleanly.
      const failed = await post<{ error: string }>("/chromium");
      expect(failed.status).toBe(500);
      const recovered = await post<{ wsEndpoint: string; lease: string }>("/chromium");
      expect(recovered.status).toBe(200);
      expect(recovered.json.wsEndpoint).toBe("ws://127.0.0.1/chromium/2");

      const stats = (await (await fetch(`${broker.url}/stats`)).json()) as {
        chromium: { asks: number; started: number };
        webkit: { asks: number; started: number };
        lent: number;
      };
      expect(stats.webkit).toEqual({ asks: 4, started: 3 });
      expect(stats.chromium).toEqual({ asks: 2, started: 2 });
      expect(stats.lent).toBe(3);
    } finally {
      await broker.stop();
    }
  });

  test("/release with broken: true evicts the member and shareBrowserLaunches falls back to launch(options)", async () => {
    const started: (EventEmitter & PooledBrowser & { closed: boolean })[] = [];
    const broker = startSharedServersBroker({
      reaperIntervalMs: 60_000,
      launchWebkit: async () => {
        const id = started.length + 1;
        const emitter = Object.assign(new EventEmitter(), {
          closed: false,
          wsEndpoint: () => `ws://127.0.0.1/webkit/${id}`,
          close: async () => {
            emitter.closed = true;
            emitter.emit("close");
          },
        });
        started.push(emitter);
        return emitter;
      },
    });
    try {
      const ownBrowser = { own: true };
      const logs: string[] = [];
      let localLaunches = 0;
      const fakeWebkit = {
        launch: async (_options?: unknown) => {
          localLaunches++;
          return ownBrowser;
        },
        connect: async () => {
          throw new Error("ws connection refused");
        },
      };
      shareBrowserLaunches(fakeWebkit, broker.url, (msg: string) => logs.push(msg), "webkit");

      const result = await fakeWebkit.launch({ headless: true });
      expect(result).toBe(ownBrowser);
      expect(localLaunches).toBe(1);
      expect(started.length).toBe(1);
      expect(started[0]!.closed).toBe(true);
      expect(logs.some((line) => line.includes("shared webkit connect failed"))).toBe(true);

      // Evicted server must not be returned to idle: the next ask starts a new one.
      const next = (await (
        await fetch(`${broker.url}/webkit`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ pid: process.pid }),
        })
      ).json()) as { wsEndpoint: string; lease: string };
      expect(next.wsEndpoint).toBe("ws://127.0.0.1/webkit/2");

      const evicted = (await (
        await fetch(`${broker.url}/release`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ lease: next.lease, broken: true }),
        })
      ).json()) as { released: boolean; evicted: boolean };
      expect(evicted).toEqual({ released: true, evicted: true });
      expect(started[1]!.closed).toBe(true);
    } finally {
      await broker.stop();
    }
  });

  test("/warm-page validates count === 0, reloadsBefore, limit subsumption, and reload invalidation", async () => {
    let middleware: ((req: IncomingMessage, res: ServerResponse) => void) | undefined;
    const hot = { send: (_payload: unknown) => {} };
    const fakeVite = {
      environments: { client: { hot, waitForRequestsIdle: async () => {}, depsOptimizer: undefined } },
      middlewares: {
        use: (route: string, fn: (req: IncomingMessage, res: ServerResponse) => void) => {
          if (route === SHARED_CONTROL) middleware = fn;
        },
      },
    } as unknown as ViteDevServer;
    const plugin = createSharedViteControlPlugin();
    (plugin.configureServer as (server: ViteDevServer) => void)(fakeVite);

    const fetchedPages: string[] = [];
    const httpServer = createHttpServer((req, res) => {
      if (req.url?.startsWith(SHARED_CONTROL)) {
        req.url = req.url.slice(SHARED_CONTROL.length) || "/";
        middleware!(req, res);
        return;
      }
      fetchedPages.push(req.url ?? "/");
      if (req.url === "/index.html") {
        res.setHeader("content-type", "text/html");
        res.end(`<script type="module" src="/mod.js"></script>`);
        return;
      }
      res.setHeader("content-type", "application/javascript");
      res.end("export const ok = 1;");
    });
    await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
    const { port } = httpServer.address() as { port: number };
    const control = `http://127.0.0.1:${port}${SHARED_CONTROL}`;
    try {
      const post = async (body: Record<string, unknown>) =>
        (await (
          await fetch(`${control}/warm-page`, {
            method: "POST",
            headers: { "content-type": "application/json" },
            body: JSON.stringify(body),
          })
        ).json()) as { recorded: boolean; reloads: number };
      const get = async (page: string, limit: number) =>
        (await (await fetch(`${control}/warm-page?${new URLSearchParams({ page, limit: String(limit) })}`)).json()) as {
          warmed: boolean;
          count?: number;
          reloads: number;
        };

      // count === 0 with limit > 0 must not poison the cache.
      expect(await post({ page: "/err.html", count: 0, limit: 4000, reloadsBefore: 0 })).toEqual({
        recorded: false,
        reloads: 0,
      });
      expect(await get("/err.html", 4000)).toEqual({ warmed: false, reloads: 0 });

      // count === 0 with limit === 0 is valid.
      expect(await post({ page: "/zero.html", count: 0, limit: 0, reloadsBefore: 0 })).toEqual({
        recorded: true,
        reloads: 0,
      });
      expect(await get("/zero.html", 0)).toEqual({ warmed: true, count: 0, reloads: 0 });

      // Missing or stale reloadsBefore is rejected.
      expect(await post({ page: "/a.html", count: 50, limit: 200 })).toEqual({ recorded: false, reloads: 0 });
      expect(await post({ page: "/a.html", count: 50, limit: 200, reloadsBefore: 2 })).toEqual({
        recorded: false,
        reloads: 0,
      });

      // Exhausted crawl (count < limit) subsumes larger limits.
      expect(await post({ page: "/a.html", count: 50, limit: 200, reloadsBefore: 0 })).toEqual({
        recorded: true,
        reloads: 0,
      });
      expect(await get("/a.html", 4000)).toEqual({ warmed: true, count: 50, reloads: 0 });

      // Capped crawl (count === limit) subsumes smaller limits, not larger ones.
      expect(await post({ page: "/capped.html", count: 200, limit: 200, reloadsBefore: 0 })).toEqual({
        recorded: true,
        reloads: 0,
      });
      expect(await get("/capped.html", 4000)).toEqual({ warmed: false, reloads: 0 });
      expect(await get("/capped.html", 100)).toEqual({ warmed: true, count: 100, reloads: 0 });

      // A full-reload invalidates cached entries and rejects stale reloadsBefore.
      hot.send({ type: "full-reload" });
      expect(await get("/a.html", 200)).toEqual({ warmed: false, reloads: 1 });
      expect(await post({ page: "/a.html", count: 50, limit: 200, reloadsBefore: 0 })).toEqual({
        recorded: false,
        reloads: 1,
      });
      expect(await post({ page: "/a.html", count: 50, limit: 200, reloadsBefore: 1 })).toEqual({
        recorded: true,
        reloads: 1,
      });

      // End-to-end warmViteServer memoization through viteStandIn.
      const standIn = viteStandIn({ address: "127.0.0.1", family: "IPv4", port }, { configFile: "/w/c.mjs" });
      expect(await warmViteServer(standIn as unknown as ViteDevServer, "/index.html")).toBe(1);
      expect(fetchedPages).toEqual(["/index.html", "/mod.js"]);
      expect(await warmViteServer(standIn as unknown as ViteDevServer, "/index.html")).toBe(1);
      expect(fetchedPages).toEqual(["/index.html", "/mod.js"]);
    } finally {
      await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    }
  });

  test("warmViteServer throws a deadline error naming timeoutMs when the warm-cache GET times out", async () => {
    const fetchedPages: string[] = [];
    const pending: ServerResponse[] = [];
    const httpServer = createHttpServer((req, res) => {
      if (req.url?.startsWith(`${SHARED_CONTROL}/warm-page`)) {
        pending.push(res);
        return;
      }
      fetchedPages.push(req.url ?? "/");
      res.end("");
    });
    await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
    const { port } = httpServer.address() as { port: number };
    const standIn = viteStandIn({ address: "127.0.0.1", family: "IPv4", port }, { configFile: "/w/c.mjs" });
    try {
      await expect(
        warmViteServer(standIn as unknown as ViteDevServer, "/index.html", { timeoutMs: 40 }),
      ).rejects.toThrow("still cold after 40 ms");
      expect(fetchedPages).toEqual([]);
    } finally {
      for (const res of pending) res.destroy();
      await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    }
  });
});
