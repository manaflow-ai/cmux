// Which launches and dev servers share the run's (support/sharedServers.ts): only the plain ones, so a file with
// its own flags, config or remote-unsafe features keeps its own, and a run without the broker changes nothing.
import { describe, expect, test } from "bun:test";
import {
  shareableLaunch,
  shareableVite,
  sharedCreateServer,
  sharedServersUrl,
  sharesFromSource,
  viteStandIn,
} from "./support/sharedServers";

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
      const stats = (await (await fetch(`${url}/stats`)).json()) as { chromium: { started: number }; lent: number };
      expect(stats).toMatchObject({ chromium: { asks: 0, started: 0 }, lent: 0 });
    } finally {
      broker.kill("SIGTERM");
      expect(await broker.exited).toBe(0);
    }
  }, 30_000);
});
