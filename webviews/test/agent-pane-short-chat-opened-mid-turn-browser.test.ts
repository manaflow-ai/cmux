// cmux-web-test-timeout: 420
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// manaflow-ai/cmux#74391: a short chat opened while a turn runs rests at the top once its older turn lands.
//
// The pane opens on the running turn's page only (its first turn sits past the page's cut, as behind a long tool
// output). A running turn is never held out of sight, so the page is drawn at the view's foot, with room above it
// for the turn still to load. The older page then lands and nothing older is left: the whole chat is shorter than
// the view, so it rests at the top. Before the fix the foot was latched for the chat's whole show, and the chat
// stayed glued to the bottom under an empty band. Real Chromium through the pane's dev entry and a stand-in daemon
// (support/papercutChat.ts). CMUX_PROOF_SHOTS=DIR keeps a still of each moment.
import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { papercutPane } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";

await requireBrowserLane("agent-pane-short-chat-opened-mid-turn-browser.test.ts", async () => {
  setDefaultTimeout(400_000);
  if (!(await probeEngineOrSkip("short chat opened mid-turn", "chromium", chromium))) return;
  let browser: Browser | undefined;
  afterAll(async () => {
    await browser?.close();
  });
  // The older page comes back after the open hold's 2.5 s deadline, as from a busy daemon.
  const OLDER_PAGE_MS = 3_000;
  const shots = process.env.CMUX_PROOF_SHOTS;
  const still = async (page: Page, name: string) => {
    if (!shots) return;
    fs.mkdirSync(shots, { recursive: true });
    await page.screenshot({ path: path.join(shots, `${name}.png`) });
  };
  /// Where the chat's first drawn row starts, measured from the transcript's top edge.
  const firstRowTop = (page: Page) =>
    page.evaluate((selector) => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const box = scroller.getBoundingClientRect();
      let top = Infinity;
      for (const row of scroller.querySelectorAll<HTMLElement>(selector)) {
        const rect = row.getBoundingClientRect();
        if (rect.height > 0 && rect.bottom > box.top && rect.top < box.bottom) top = Math.min(top, rect.top);
      }
      return Math.round(top - box.top);
    }, TRANSCRIPT_ROW);
  const settle = (page: Page) =>
    page.evaluate(async () => {
      for (let i = 0; i < 12; i++) await window.cmuxPaintFrame();
    });

  test("a short chat opened during a running turn rests at the top once its older turn lands", async () => {
    browser = await chromium.launch({ headless: true });
    // One finished turn and a running one. Attach sends only the running turn's four records.
    const pane = await papercutPane(() => browser!, {
      turns: 1,
      running: true,
      attachPage: 4,
      daemonIndexes: true,
      eventsLatencyMs: OLDER_PAGE_MS,
      ready: TRANSCRIPT_ROW,
    });
    try {
      const page = await pane.open({ width: 900, height: 700 });
      await settle(page);
      // The running page is drawn at the foot while its older turn loads: the case the latch kept.
      const opened = await firstRowTop(page);
      await still(page, "1-opened-mid-turn");
      expect(await page.getByText("Answer 1:", { exact: false }).count()).toBe(0);
      expect(opened).toBeGreaterThan(200);
      // The older turn lands; nothing older is left, and the chat is shorter than the view.
      await page.getByText("Answer 1:", { exact: false }).first().waitFor({ state: "attached", timeout: 60_000 });
      await settle(page);
      const landed = await firstRowTop(page);
      await still(page, "2-older-turn-landed");
      console.log(`first row top: opened ${opened} px, after the older turn landed ${landed} px`);
      expect(landed).toBeLessThan(80);
      await page.close();
    } finally {
      await pane.close();
    }
  });
});
