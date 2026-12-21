// Under scripts/ci/run-webviews-tests.sh the browser files borrow warm Chromiums and Vite dev servers from the
// run's pools, one file at a time (support/sharedServers.ts): about 950 files each launched a Chromium of their
// own and 750 each started and warmed a dev server of their own. Leo, 2026-12-15: "make sure you have lots of
// virtual clock and optimized fast meaningful ci when you add them/when you see opportunities to improve them".
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane). Run it as the
// runner runs it: CMUX_BROWSER_TESTS=1 ../scripts/ci/run-webviews-tests.sh test/shared-servers.test.ts
// (a bare `bun test` of this file has no pools, so its one test skips).
import { describe, expect, test } from "bun:test";
import path from "node:path";
import { chromium, webkit } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";

type Stats = {
  chromium: { asks: number; started: number };
  webkit: { asks: number; started: number };
  lent: number;
};

await requireBrowserLane("shared-servers.test.ts", async () => {
  /** run-webviews-tests.sh exports CMUX_WEB_TEST_TIMEOUT_MS to every file it runs. */
  const underRunner = process.env.CMUX_WEB_TEST_TIMEOUT_MS !== undefined;
  const webviews = path.resolve(import.meta.dir, "..");
  const options = {
    configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
    server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
    logLevel: "error" as const,
  };
  const portOf = (server: { httpServer: unknown }) =>
    (server.httpServer as { address: () => { port: number } }).address().port;

  describe("warm browsers and dev servers lent one file at a time", () => {
    test.if(underRunner)(
      "a file borrows a warm Chromium and Vite server, has them to itself, and the next file gets them clean",
      async () => {
        const url = process.env.CMUX_WEB_TEST_SHARED_SERVERS;
        expect(url, "run-webviews-tests.sh named no shared servers (CMUX_WEB_TEST_SHARED_SERVERS)").toMatch(
          /^http:\/\/127\.0\.0\.1:\d+$/,
        );
        const stats = async () => (await (await fetch(`${url}/stats`)).json()) as Stats;
        const returned = async () => {
          // The broker takes a lease back once the file's close or disconnect reaches it.
          // fixed-wait: a poll of the broker's count, ending as soon as it reads 0, at most 5 s.
          for (let tries = 0; (await stats()).lent > 0 && tries < 50; tries++) await Bun.sleep(100);
          return stats();
        };

        // A dev server one file closes is the next file's, warm; two held at once are two servers.
        const { createServer } = await import("vite");
        const first = await createServer(options);
        await first.listen();
        const page = await fetch(`http://127.0.0.1:${portOf(first)}/`);
        expect(page.status).toBe(200);
        expect(await page.text()).toContain("<script");
        // What a gallery warm-up reads off its server (galleryFrame.ts) waits in the pooled one.
        const client = (first as unknown as { environments: { client: { waitForRequestsIdle: () => Promise<void> } } })
          .environments.client;
        await client.waitForRequestsIdle();
        const held = await createServer(options);
        expect(portOf(held)).not.toBe(portOf(first));
        await first.close();
        await returned();
        const next = await createServer(options);
        expect([portOf(first), portOf(held)]).toContain(portOf(next));
        const port = portOf(next);

        // A browser held by one file is its own: another file at the same time gets another.
        const one = await chromium.launch({ headless: true });
        const mine = await one.newContext();
        const tab = await mine.newPage();
        await tab.goto(`http://127.0.0.1:${port}/`, { waitUntil: "commit" });
        await tab.evaluate(() => localStorage.setItem("shared-servers", "mine"));
        const other = await chromium.launch({ headless: true });
        expect(other.contexts()).toEqual([]);
        await other.close();
        await one.close();
        // One that file closed is the next file's, started once, with none of its contexts or storage left.
        const lent = await returned();
        const after = await chromium.launch({ headless: true });
        expect((await stats()).chromium.started, "a returned browser was started again, not lent").toBe(
          lent.chromium.started,
        );
        expect(after.contexts()).toEqual([]);
        const theirs = await after.newContext();
        const theirTab = await theirs.newPage();
        await theirTab.goto(`http://127.0.0.1:${port}/`, { waitUntil: "commit" });
        expect(await theirTab.evaluate(() => localStorage.getItem("shared-servers"))).toBeNull();
        await after.close();

        // WebKit launches pool and reuse the same way Chromium launches do.
        const wkOne = await webkit.launch({ headless: true });
        expect(wkOne.contexts()).toEqual([]);
        await wkOne.close();
        const wkLent = await returned();
        const wkTwo = await webkit.launch({ headless: true });
        expect((await stats()).webkit.started, "a returned WebKit browser was started again, not lent").toBe(
          wkLent.webkit.started,
        );
        expect(wkTwo.contexts()).toEqual([]);
        await wkTwo.close();

        // A launch with flags of its own (BeginFrame control) still gets a browser of its own.
        const asked = (await stats()).chromium.asks;
        const own = await chromium.launch({ headless: true, args: ["--renderer-process-limit=1"] });
        expect((await stats()).chromium.asks).toBe(asked);
        await own.close();
        await next.close();
        await held.close();
      },
      120_000,
    );
  });
});
