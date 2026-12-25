// l10n-allow-file: local chat fixture.
import { expect, test } from "bun:test";
import { chromium } from "playwright";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";
import { SESSION_INFO_SHOWN, SESSION_INFO_TOGGLE } from "../src/agent-session/acpmux/session-info/sessionInfoSelectors";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { PAPERCUT_CHAT, papercutPane } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("session-info-location.test.ts", async () => {
  if (!(await probeEngineOrSkip("session-info-location.test.ts", "chromium", chromium))) return;
  test("Session Info follows the same chat home and back without replacing its draft or transcript", async () => {
    const browser = await chromium.launch({ headless: true });
    const pane = await papercutPane(() => browser, {
      turns: 1,
      running: false,
      session: { harness: "cloud-v2", family: "claude" },
    });
    try {
      const page = await pane.open({ width: 1600, height: 800 });
      await page.evaluate(() => {
        window.cmuxAcpmuxBridge?.applyHeaderState?.({ inspector: true, version: 2 });
      });
      await page.locator(SESSION_INFO_TOGGLE).click();
      const panel = page.locator(SESSION_INFO_SHOWN);
      const machine = panel.locator("[data-machine-kind]");
      const card = panel.getByTestId("session-info-machine-card");
      const observe = (place: "cloud" | "local") => {
        const cloud = { backend: "v2", machineId: "m1", status: "idle", moved: { place, policy: "auto" } };
        const update = { sessionUpdate: "session_info_update", _meta: { "cmux.cloud": cloud } };
        pane.record(
          "session_info_update",
          { method: "session/update", params: { sessionId: PAPERCUT_CHAT, update } },
          "in",
        );
      };
      observe("cloud");
      await card.waitFor();
      expect(await machine.getAttribute("data-machine-kind")).toBe("cloud");
      const editor = page.locator(COMPOSER_EDITOR);
      await editor.click();
      await page.keyboard.type("unsent draft");
      await page.keyboard.press("Shift+ArrowLeft");
      const field = await editor.elementHandle();
      const reply = await page.locator(TRANSCRIPT_ROW).filter({ hasText: "Answer 1:" }).elementHandle();
      for (const place of ["local", "cloud"] as const) {
        observe(place);
        await panel.locator(`[data-machine-kind="${place}"]`).waitFor({ timeout: 5000 });
        expect(await card.count()).toBe(place === "cloud" ? 1 : 0);
        expect(await field.evaluate((node) => node.isConnected && node.textContent)).toBe("unsent draft");
        expect(await page.evaluate(() => window.getSelection()?.toString())).toBe("t");
        expect(await reply.evaluate((node) => node.isConnected)).toBe(true);
      }
      expect(pane.prompts).toHaveLength(0);
    } finally {
      await browser.close();
      await pane.close();
    }
  }, 300_000);
});
