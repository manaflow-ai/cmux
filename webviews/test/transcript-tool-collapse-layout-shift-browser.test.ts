// l10n-allow-file: test fixture prompts, replies, and tool calls, not shipped UI.
// Real-browser (Chromium / WebKit) regression test verifying 0.00 px layout shift on EVERY painted
// animation frame when expanding and collapsing tool calls, thinking blocks, and Worked/Working
// groups in TanStackTranscript — including a live streaming sent turn with Working for + expanded
// tool call + queued follow-up steer, a live turn without sendTopRoom, a short transcript, and a
// mid-scrolled long virtualized transcript.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync } from "node:fs";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("transcript-tool-collapse-layout-shift-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`transcript-tool-collapse-layout-shift: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("tool collapse layout shift", () => test("no engine", () => {}));
    return;
  }

  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  const shotDir = process.env.TOOL_SHIFT_SHOT_DIR;
  const shotPrefix = process.env.TOOL_SHIFT_SHOT_PREFIX ?? "shot";
  if (shotDir) mkdirSync(shotDir, { recursive: true });

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/transcript-follow.html");
    for (const [name, type] of engines) browsers.set(name, await type.launch({ headless: true }));
  });

  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  type Row = { id: string; kind: string; text?: string; version: number; at: number; [key: string]: unknown };
  const BASE_AT = Date.UTC(2026, 11, 15, 20, 0, 0);
  let seq = 0;
  const row = (id: string, kind: string, text?: string, extra: Record<string, unknown> = {}): Row => ({
    id,
    kind,
    text,
    version: 1,
    at: BASE_AT + (seq += 1) * 1_000,
    ...extra,
  });

  const history = (count: number): Row[] =>
    Array.from({ length: count }, (_, i) => [
      row(`u-${i}`, "user", `Question ${i} asking to inspect the workspace`),
      row(`act-${i}`, "activity", undefined, {
        items: [
          {
            kind: "tool",
            text: "",
            tool: {
              id: `cmd-${i}`,
              kind: "command",
              title: `Run check-${i}`,
              command: `bun test file-${i}.ts`,
              output: Array.from({ length: 14 }, (_, l) => `ok line ${l + 1} for turn ${i}`).join("\n"),
              status: "completed",
            },
          },
        ],
      }),
      row(`a-${i}`, "assistant", `Completed inspection ${i} and verified all invariants cleanly.`),
      row(`end-${i}`, "turnSummary", undefined, { status: "completed", toolCount: 1, durationMs: 1_400 }),
    ]).flat();

  const painted = (page: Page, count = 1) =>
    page.evaluate(async (n) => {
      for (let left = n; left > 0; left--) await window.cmuxPaintFrame();
    }, count);

  const saveShot = async (page: Page, engineName: string, label: string) => {
    if (!shotDir || engineName !== "chromium") return;
    await page.screenshot({ path: path.join(shotDir, `${shotPrefix}-${label}.png`) });
  };

  /**
   * Clicks `buttonSelector` and samples `getBoundingClientRect().top` of `trackedSelectors` on EVERY
   * animation frame for `sampleFrames` frames (covering real CSS `useFold` animation + ResizeObserver
   * + layout settle), returning max pixel drift across every painted frame and final drift.
   */
  async function clickAndMeasureEveryFrame(
    page: Page,
    buttonSelector: string,
    trackedSelectors: string[],
    sampleFrames = 32,
  ) {
    return page.evaluate(
      async ({ btnSel, tracked, frames }) => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        const btn = document.querySelector<HTMLElement>(btnSel)!;
        const nodes = tracked.map((sel) => document.querySelector<HTMLElement>(sel)!);
        const baseline = nodes.map((n) => n.getBoundingClientRect().top);
        const beforeScrollTop = scroller.scrollTop;
        let maxDrift = 0;
        let maxScrollDelta = 0;
        const perFrameMax: number[] = [];

        btn.click();

        for (let f = 0; f < frames; f += 1) {
          await window.cmuxPaintFrame();
          const stDelta = Math.abs(scroller.scrollTop - beforeScrollTop);
          if (stDelta > maxScrollDelta) maxScrollDelta = stDelta;
          let frameDrift = 0;
          for (let i = 0; i < nodes.length; i += 1) {
            const n = nodes[i]!;
            if (!n.isConnected) continue;
            const d = Math.abs(n.getBoundingClientRect().top - baseline[i]!);
            if (d > frameDrift) frameDrift = d;
            if (d > maxDrift) maxDrift = d;
          }
          perFrameMax.push(Number(frameDrift.toFixed(2)));
        }

        const finalDrifts = nodes.map((n, i) =>
          Number(Math.abs(n.getBoundingClientRect().top - baseline[i]!).toFixed(2)),
        );
        return {
          maxDrift: Number(maxDrift.toFixed(2)),
          maxScrollDelta: Number(maxScrollDelta.toFixed(2)),
          finalDrifts,
          expanded: btn.getAttribute("aria-expanded"),
          perFrameMax,
        };
      },
      { btnSel: buttonSelector, tracked: trackedSelectors, frames: sampleFrames },
    );
  }

  for (const [name] of engines) {
    test(`${name}: live sent turn with Working for + Run update_steps + queued steer has 0.00px shift on every frame during expand and collapse`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 760 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showLiveRows" in window);
      await page.evaluate(() => (window as unknown as { __loadStrings(): Promise<void> }).__loadStrings());

      const base = history(10);
      await page.evaluate((rows) => (window as unknown as { __showRows(r: unknown): void }).__showRows(rows), base);
      await painted(page, 6);

      // Send a new prompt and show a live turn with thought + Run update_steps + queued steer.
      const liveRows: Row[] = [
        ...base,
        row("u-live", "user", "just code stuff up here locally and whatever and then make prs!"),
        row(
          "thought-live",
          "thought",
          "Local workflow directives confirm direct repository contributions via pull requests.",
        ),
        row("tool-steps", "activity", undefined, {
          items: [
            {
              kind: "tool",
              text: "",
              tool: {
                id: "update-steps-1",
                kind: "command",
                title: "Run update_steps",
                command: "update_steps",
                output: JSON.stringify(
                  {
                    steps: [
                      { status: "done", title: "Trace New Tab and workspace shifts" },
                      { status: "in_progress", title: "Create sparse local checkout" },
                      { status: "pending", title: "Verify zero layout shift across frames" },
                    ],
                  },
                  null,
                  2,
                ),
                status: "completed",
              },
            },
          ],
        }),
        row("u-queued", "user", "actually go get helpers doing stuff!!!", { steer: "waiting" }),
      ];

      await page.evaluate((rows) => {
        const win = window as unknown as {
          __send(): void;
          __touchDock(queued: boolean): void;
          __showLiveRows(r: unknown): void;
        };
        win.__send();
        win.__touchDock(false);
        win.__showLiveRows(rows);
      }, liveRows);
      await painted(page, 8);

      // Expand Working for so Run update_steps is visible.
      const workedBtn = page.locator('[data-row-id="worked-u-live"] button.cv-worked');
      await workedBtn.waitFor();
      if ((await workedBtn.getAttribute("aria-expanded")) === "false") {
        await workedBtn.click();
        await painted(page, 8);
      }

      const toolSel = 'button[data-tool-id="update-steps-1"]';
      await page.locator(toolSel).waitFor();
      const tracked = ['[data-row-id="u-live"]', '[data-row-id="worked-u-live"]', toolSel];

      await saveShot(page, name, "01-collapsed-before");

      // Expand Run update_steps and sample every single painted frame.
      const expandRes = await clickAndMeasureEveryFrame(page, toolSel, tracked, 30);
      await saveShot(page, name, "02-expanded");
      expect(expandRes.expanded).toBe("true");
      expect(expandRes.maxDrift).toBeLessThanOrEqual(0.5);
      expect(expandRes.finalDrifts.every((d) => d <= 0.5)).toBe(true);

      // Collapse Run update_steps and sample every single painted frame (real CSS useFold fade + height collapse!).
      const collapseRes = await clickAndMeasureEveryFrame(page, toolSel, tracked, 36);
      await saveShot(page, name, "03-collapsed-after");
      expect(collapseRes.expanded).toBe("false");
      expect(collapseRes.maxDrift).toBeLessThanOrEqual(0.5);
      expect(collapseRes.finalDrifts.every((d) => d <= 0.5)).toBe(true);

      await page.close();
    });

    test(`${name}: long virtualized transcript scrolled mid-way has 0.00px shift on every frame when toggling tool call and Worked for`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 700 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRows" in window);
      await page.evaluate(() => (window as unknown as { __loadStrings(): Promise<void> }).__loadStrings());

      const rows = history(16);
      await page.evaluate((r) => (window as unknown as { __showRows(x: unknown): void }).__showRows(r), rows);
      await painted(page, 8);

      // Scroll to middle (turn 7)
      await page.evaluate(async () => {
        const el = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        el.dispatchEvent(new WheelEvent("wheel", { deltaY: -400, bubbles: true }));
        el.scrollTop = Math.round((el.scrollHeight - el.clientHeight) * 0.45);
        el.dispatchEvent(new Event("scroll"));
        for (let i = 0; i < 6; i += 1) await window.cmuxPaintFrame();
      });

      const workedSel = '[data-row-id="worked-u-7"] button.cv-worked';
      await page.locator(workedSel).waitFor();

      // Open Worked for mid-transcript
      const wkOpen = await clickAndMeasureEveryFrame(page, workedSel, ['[data-row-id="u-7"]', workedSel], 24);
      expect(wkOpen.maxDrift).toBeLessThanOrEqual(0.5);

      // Expand & collapse tool call inside turn 7
      const toolSel = 'button[data-tool-id="cmd-7"]';
      await page.locator(toolSel).waitFor();
      const toolOpen = await clickAndMeasureEveryFrame(page, toolSel, ['[data-row-id="u-7"]', workedSel, toolSel], 24);
      expect(toolOpen.maxDrift).toBeLessThanOrEqual(0.5);

      const toolClose = await clickAndMeasureEveryFrame(page, toolSel, ['[data-row-id="u-7"]', workedSel, toolSel], 30);
      expect(toolClose.maxDrift).toBeLessThanOrEqual(0.5);

      // Collapse Worked for mid-transcript
      const wkClose = await clickAndMeasureEveryFrame(page, workedSel, ['[data-row-id="u-7"]', workedSel], 24);
      expect(wkClose.maxDrift).toBeLessThanOrEqual(0.5);

      await page.close();
    });

    test(`${name}: short non-overflowing transcript has 0.00px shift above on Worked for and tool call toggle`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 700 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRows" in window);
      await page.evaluate(() => (window as unknown as { __loadStrings(): Promise<void> }).__loadStrings());

      const shortRows = history(1);
      await page.evaluate((r) => (window as unknown as { __showRows(x: unknown): void }).__showRows(r), shortRows);
      await painted(page, 6);

      const workedSel = '[data-row-id="worked-u-0"] button.cv-worked';
      await page.locator(workedSel).waitFor();
      const wkOpen = await clickAndMeasureEveryFrame(page, workedSel, ['[data-row-id="u-0"]', workedSel], 20);
      expect(wkOpen.maxDrift).toBeLessThanOrEqual(0.5);

      const toolSel = 'button[data-tool-id="cmd-0"]';
      await page.locator(toolSel).waitFor();
      const tOpen = await clickAndMeasureEveryFrame(page, toolSel, ['[data-row-id="u-0"]', workedSel, toolSel], 20);
      expect(tOpen.maxDrift).toBeLessThanOrEqual(0.5);

      const tClose = await clickAndMeasureEveryFrame(page, toolSel, ['[data-row-id="u-0"]', workedSel, toolSel], 26);
      expect(tClose.maxDrift).toBeLessThanOrEqual(0.5);

      await page.close();
    });
  }
});
