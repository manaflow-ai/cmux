// cmux-web-test-timeout: 420
// l10n-allow-file: the mock daemon's fixture turns, not shipped UI.
// A turn ending re-renders the rows it changed, not every prompt and footer in the chat (ask-e926132fbb: the
// pane stays smooth at 120 Hz with lots going on). The latest completed turn (`latestForkSeq`, the only Fork
// target unless every turn forks) moves on every turn end. It rode in TurnActions, so the turn end's one
// urgent commit re-rendered every mounted UserBubble, TurnFooter and RewindButton through the context,
// as did each prompt's own and edit turns (new maps once a prompt is added): about 20 of each per turn
// end in bench/thread-rail-hover.bench.ts RENDERS=1. They are now a store (turnSeqsStore.ts) each row
// selects its own number from, so only rows whose number moved render for it.
//
// The real pane (`?mock`: the real direct client against the in-page mock daemon), a chat of 40 light
// turns seeded through attach, then one more turn streamed and ended (`loadRun`, no tool calls, no
// scrolling), counted by component with the DevTools-hook probe (bench/renderCounts.ts).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { addRenderCountProbe, renderCountsReset, renderCountsTake } from "../bench/renderCounts";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-turn-end-renders.test.ts", async () => {
  setDefaultTimeout(400_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/?mock");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /// The new turn's own prompt and footer render while it streams and ends, and the two rows the Fork
  /// target moves between render once each; before, every mounted one did (20 and more).
  const OWN = 8;

  test("a turn ending re-renders the rows it changed, not every prompt and footer", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 1400 } });
    await addRenderCountProbe(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/?mock`);
    await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
    const seeded = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug.loadSeed(40, { light: true }))) as Record<
      string,
      any
    >;
    expect(seeded.error).toBeUndefined();
    const run = () =>
      page.evaluate(() =>
        (window as any).cmuxAcpmuxDebug.loadRun({
          seconds: 1,
          chunk_chars: 24,
          chunk_ms: 12,
          tool_every: 0,
          scroll_speed: 0,
        }),
      ) as Promise<Record<string, any>>;
    // One turn first, so the second starts from a chat whose newest turn already ended in this page.
    expect((await run()).error).toBeUndefined();
    await renderCountsReset(page);
    expect((await run()).error).toBeUndefined();
    await page.waitForTimeout(500);
    const counts = await renderCountsTake(page);
    await page.close();
    const rerenders = (name: string) =>
      (counts.byComponent[name] ?? 0) - (counts.mountsByComponent[name] ?? 0);
    const report = {
      commits: counts.commits,
      renders: counts.renders,
      UserBubble: rerenders("UserBubble"),
      TurnFooter: rerenders("TurnFooter"),
      RewindButton: rerenders("RewindButton"),
    };
    console.log(`TURN-END-RENDERS ${JSON.stringify(report)}`);
    // The probe saw the pane's components by name (the dev server's unminified React).
    expect(counts.byComponent.AcpmuxPane ?? 0).toBeGreaterThan(0);
    expect(report.UserBubble, "prompt bubbles re-rendered by a turn end").toBeLessThanOrEqual(OWN);
    expect(report.TurnFooter, "turn footers re-rendered by a turn end").toBeLessThanOrEqual(OWN);
    expect(report.RewindButton, "Rewind buttons re-rendered by a turn end").toBeLessThanOrEqual(OWN);
  });
});
