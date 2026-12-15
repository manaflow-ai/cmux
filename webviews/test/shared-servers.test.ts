// Under scripts/ci/run-webviews-tests.sh every browser file shares the run's one Chromium and one Vite dev server
// per config (support/sharedServers.ts): about 950 files each launched a Chromium of their own and 750 each
// started and warmed a dev server of their own. Leo, 2026-12-15: "make sure you have lots of virtual clock
// and optimized fast meaningful ci when you add them/when you see opportunities to improve them".
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane). Run it as the
// runner runs it: CMUX_BROWSER_TESTS=1 ../scripts/ci/run-webviews-tests.sh test/shared-servers.test.ts
// (a bare `bun test` of this file has no shared servers, so its one test skips).
import { describe, expect, test } from "bun:test";
import path from "node:path";
import { chromium } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";

/** run-webviews-tests.sh exports CMUX_WEB_TEST_TIMEOUT_MS to every file it runs. */
const underRunner = process.env.CMUX_WEB_TEST_TIMEOUT_MS !== undefined;

await requireBrowserLane("shared-servers.test.ts", async () => {
  const webviews = path.resolve(import.meta.dir, "..");
  const options = {
    configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
    server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
    logLevel: "error" as const,
  };
  const portOf = (server: { httpServer: unknown }) =>
    (server.httpServer as { address: () => { port: number } }).address().port;

  describe("one browser and one dev server per config for the run", () => {
    test.if(underRunner)(
      "files get the run's Chromium and Vite server, each with browser contexts of its own",
      async () => {
        const url = process.env.CMUX_WEB_TEST_SHARED_SERVERS;
        expect(url, "run-webviews-tests.sh named no shared servers (CMUX_WEB_TEST_SHARED_SERVERS)").toMatch(
          /^http:\/\/127\.0\.0\.1:\d+$/,
        );
        const stats = async () =>
          (await (await fetch(`${url}/stats`)).json()) as { asks: { chromium: number; vite: Record<string, number> } };

        // Two servers of one config, as two files start them: one shared server.
        const { createServer } = await import("vite");
        const first = await createServer(options);
        const second = await createServer(options);
        await first.listen();
        await second.listen();
        expect(portOf(second)).toBe(portOf(first));
        const page = await fetch(`http://127.0.0.1:${portOf(first)}/`);
        expect(page.status).toBe(200);
        expect(await page.text()).toContain("<script");
        // What a gallery warm-up reads off its server (galleryFrame.ts) waits in the shared one.
        const client = (second as unknown as { environments: { client: { waitForRequestsIdle: () => Promise<void> } } })
          .environments.client;
        await client.waitForRequestsIdle();
        // Closing one file's server leaves it to the next file.
        await first.close();
        expect((await fetch(`http://127.0.0.1:${portOf(second)}/`)).status).toBe(200);

        // Two launches, as two files launch: both the run's browser, asked for twice.
        const asked = (await stats()).asks.chromium;
        const one = await chromium.launch({ headless: true });
        const other = await chromium.launch({ headless: true });
        expect((await stats()).asks.chromium).toBe(asked + 2);
        const mine = await one.newContext();
        const theirs = await other.newContext();
        // Each sees only its own contexts: one file's pages, cookies and storage are not another's.
        expect(one.contexts()).toEqual([mine]);
        expect(other.contexts()).toEqual([theirs]);
        const tab = await mine.newPage();
        await tab.goto(`http://127.0.0.1:${portOf(second)}/`, { waitUntil: "commit" });
        await tab.evaluate(() => localStorage.setItem("shared-servers", "mine"));
        const theirTab = await theirs.newPage();
        await theirTab.goto(`http://127.0.0.1:${portOf(second)}/`, { waitUntil: "commit" });
        expect(await theirTab.evaluate(() => localStorage.getItem("shared-servers"))).toBeNull();
        // One file closing its browser leaves the run's browser to the others.
        await one.close();
        expect(other.isConnected()).toBe(true);
        expect(await theirTab.evaluate(() => 1 + 1)).toBe(2);
        await other.close();

        // A launch with flags of its own (BeginFrame control) still gets a browser of its own.
        const own = await chromium.launch({ headless: true, args: ["--renderer-process-limit=1"] });
        expect((await stats()).asks.chromium).toBe(asked + 2);
        await own.close();
        await second.close();
      },
      120_000,
    );
  });
});
