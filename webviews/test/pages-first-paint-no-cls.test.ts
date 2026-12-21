// Non-agent React pages hold their first-frame paint probe (`window.__cmuxPaintAfter` via `holdFirstPaint` /
// `holdPaintUntil`) until their first screen is in, and must not shift layout or paint loading/empty flashes
// when the host reveals them. Verified in real headless Chromium against the pages dev server.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("pages-first-paint-no-cls.test.ts", async () => {
  setDefaultTimeout(120_000);

  const PAGES = [
    { name: "home-channels", path: "/home-channels/?mock" },
    { name: "apps", path: "/apps/?mock" },
    { name: "history", path: "/history/?mock" },
    { name: "stash", path: "/stash/?mock" },
    { name: "keybindings", path: "/keybindings/?mock" },
    { name: "forum", path: "/forum/?mock" },
  ] as const;

  let server: Awaited<ReturnType<typeof import("vite").createServer>>;
  let browser: Browser;
  let base: string;

  beforeAll(async () => {
    const { createServer } = await import("vite");
    const root = path.resolve(import.meta.dir, "..");
    server = await createServer({
      root,
      configFile: path.join(root, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1" },
      logLevel: "error",
    });
    await server.listen();
    base = `http://127.0.0.1:${(server.httpServer!.address() as { port: number }).port}`;
    browser = await chromium.launch({ headless: true });
  });

  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const entry of PAGES) {
    test(`${entry.name} registers __cmuxPaintAfter before DOMContentLoaded and paints settled with zero CLS`, async () => {
      const context = await browser.newContext({ viewport: { width: 1100, height: 760 } });
      const page = await context.newPage();
      try {
        await page.addInitScript(() => {
          const audit = {
            hasPaintAfter: false,
            paintFiredAt: null as number | null,
            atPaint: null as { childCount: number; busy: boolean; text: string } | null,
            shifts: [] as Array<{ value: number; t: number }>,
          };
          (window as unknown as { __pageAudit: typeof audit }).__pageAudit = audit;
          new PerformanceObserver((list) => {
            for (const item of list.getEntries() as Array<
              PerformanceEntry & { value?: number; hadRecentInput?: boolean }
            >) {
              if (item.hadRecentInput) continue;
              audit.shifts.push({ value: item.value ?? 0, t: item.startTime });
            }
          }).observe({ type: "layout-shift", buffered: true });

          const runProbe = () => {
            const wait = (window as unknown as { __cmuxPaintAfter?: Promise<unknown> }).__cmuxPaintAfter;
            audit.hasPaintAfter = Boolean(wait && typeof wait.then === "function");
            const snap = () =>
              requestAnimationFrame(() =>
                setTimeout(() => {
                  const root = document.getElementById("root");
                  audit.paintFiredAt = performance.now();
                  audit.atPaint = {
                    childCount: root?.querySelectorAll("*").length ?? 0,
                    busy: Boolean(document.querySelector('[aria-busy="true"]')),
                    text: (root?.textContent ?? "").replace(/\s+/g, " ").trim(),
                  };
                }, 0),
              );
            if (wait && typeof wait.then === "function") void wait.then(snap, snap);
            else snap();
          };
          if (document.readyState === "loading") {
            document.addEventListener("DOMContentLoaded", runProbe, { once: true });
          } else {
            runProbe();
          }
        });

        await page.goto(`${base}${entry.path}`, { waitUntil: "domcontentloaded", timeout: 60_000 });
        await page.waitForFunction(
          () => (window as unknown as { __pageAudit?: { atPaint?: unknown } }).__pageAudit?.atPaint !== null,
          { timeout: 15_000 },
        );
        // Allow two animation frames after the paint probe settles to catch any late hydration shifts.
        await page.evaluate(
          () => new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))),
        );

        const result = await page.evaluate(() => {
          const root = document.getElementById("root");
          const audit = (
            window as unknown as {
              __pageAudit: {
                hasPaintAfter: boolean;
                atPaint: { childCount: number; busy: boolean; text: string } | null;
                shifts: Array<{ value: number; t: number }>;
              };
            }
          ).__pageAudit;
          return {
            hasPaintAfter: audit.hasPaintAfter,
            atPaint: audit.atPaint,
            finalChildren: root?.querySelectorAll("*").length ?? 0,
            cls: audit.shifts.reduce((sum, s) => sum + s.value, 0),
            shiftCount: audit.shifts.length,
          };
        });

        expect(result.hasPaintAfter).toBe(true);
        expect(result.atPaint).not.toBeNull();
        expect(result.atPaint!.busy).toBe(false);
        expect(result.atPaint!.childCount).toBeGreaterThan(0);
        expect(result.atPaint!.childCount).toBe(result.finalChildren);
        expect(result.shiftCount).toBe(0);
        expect(result.cls).toBe(0);
      } finally {
        await context.close();
      }
    });
  }
});
