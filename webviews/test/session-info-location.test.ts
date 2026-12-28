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

  // Let the fixture's dev host offer Add repository without connecting a repository.
  function offerRepositories() {
    type Host = { messageHandlers: { cmuxPage: { postMessage(request: { op?: string }): Promise<unknown> } } };
    let host: Host | undefined;
    Object.defineProperty(window, "webkit", {
      configurable: true,
      get: () => host,
      set(next: Host) {
        host = next;
        const handler = next.messageHandlers.cmuxPage;
        const post = handler.postMessage.bind(handler);
        handler.postMessage = async (request) => {
          const reply = await post(request);
          if (request.op === "cmux.agent.handshake") {
            const handshake = reply as { value: object };
            return { ...handshake, value: { ...handshake.value, cloudRepositoryAvailable: true } };
          }
          return reply;
        };
      },
    });
  }

  test("Session Info follows the same chat home and back without replacing its draft or transcript", async () => {
    const browser = await chromium.launch({ headless: true });
    const pane = await papercutPane(() => browser, {
      turns: 1,
      running: false,
      session: { harness: "cloud-v2", family: "claude" },
    });
    try {
      const page = await pane.open({ width: 1600, height: 800 }, async (page) => {
        await page.addInitScript(offerRepositories);
      });
      await page.evaluate(() => {
        window.cmuxAcpmuxBridge?.applyHeaderState?.({ inspector: true, version: 2 });
      });
      await page.locator(SESSION_INFO_TOGGLE).click();
      const panel = page.locator(SESSION_INFO_SHOWN);
      const card = panel.getByTestId("session-info-machine-card");
      const observe = async (place: "cloud" | "local") => {
        const cloud = { backend: "v2", machineId: "m1", status: "idle", moved: { place, policy: "auto" } };
        const update = { sessionUpdate: "session_info_update", _meta: { "cmux.cloud": cloud } };
        pane.record(
          "session_info_update",
          { method: "session/update", params: { sessionId: PAPERCUT_CHAT, update } },
          "in",
        );
        await panel.locator(`[data-machine-kind="${place}"]`).waitFor({ timeout: 5000 });
        expect(await card.count()).toBe(place === "cloud" ? 1 : 0);
      };
      await observe("cloud");
      const add = panel.getByRole("button", { name: "Add repository" });
      const search = page.getByRole("textbox", { name: "Search repositories" });
      await add.click({ timeout: 5000 });
      await search.waitFor({ timeout: 5000 });
      await observe("local");
      expect(await add.count()).toBe(0);
      await search.waitFor({ state: "hidden", timeout: 5000 });
      const editor = page.locator(COMPOSER_EDITOR);
      const settleEditor = () =>
        page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
      await editor.click();
      await settleEditor();
      await page.keyboard.type("unsent draft");
      const field = await editor.elementHandle();
      const reply = await page.locator(TRANSCRIPT_ROW).filter({ hasText: "Answer 1:" }).elementHandle();
      const checkDraft = async (draft: string) => {
        expect(await field.evaluate((node) => node.isConnected && node.textContent)).toBe(draft);
        expect(await field.evaluate((node) => document.activeElement === node)).toBe(true);
        expect(await page.evaluate(() => window.getSelection()?.toString())).toBe(draft.at(-1));
        expect(await reply.evaluate((node) => node.isConnected)).toBe(true);
      };
      const selectLast = async (draft: string) => {
        await page.keyboard.press("Shift+ArrowLeft");
        await settleEditor();
        await checkDraft(draft);
      };
      await selectLast("unsent draft");
      await observe("cloud");
      await checkDraft("unsent draft");
      expect(await add.getAttribute("aria-expanded")).toBe("false");
      await page.keyboard.type("!");
      expect(await field.evaluate((node) => node.textContent)).toBe("unsent draf!");
      await selectLast("unsent draf!");
      for (const place of ["local", "cloud"] as const) {
        await observe(place);
        await checkDraft("unsent draf!");
      }
      // Hold a wake across the panel's list refresh. The other machine has the same name.
      const report = await page.evaluateHandle(async () => {
        const url = "/cloudMachines.ts";
        const machines = (await import(
          /* @vite-ignore */ url
        )) as typeof import("../src/agent-session/acpmux/cloudMachines");
        let stage = "paused";
        let wake: ReturnType<typeof Promise.withResolvers<void>>;
        machines.routeCloudMachines(async (method) => {
          if (method === "cloudMachine.resume") {
            wake = Promise.withResolvers<void>();
            return wake.promise;
          }
          return {
            signedIn: true,
            loaded: true,
            machines: [
              { id: "m2", name: "Studio", stage: "ready" },
              { id: "m1", name: "Studio", stage },
            ],
          };
        });
        return async (next: string) => {
          if (next === "success") {
            stage = "ready";
            return wake.resolve();
          }
          if (next === "refusal") return wake.reject(new Error("wake refused"));
          stage = next;
          await machines.refreshCloudMachines();
          if (stage === "ready") wake.reject(new Error("late wake refusal"));
        };
      });
      const listed = async (stage: string, word: string) => {
        await report.evaluate((refresh, next) => refresh(next), stage);
        await card.getByText(word, { exact: true }).waitFor({ timeout: 3000 });
      };
      await listed("paused", "Asleep");
      const wake = card.getByRole("button", { name: "Wake machine" });
      const startWake = async () => {
        await wake.click();
        await editor.click();
        await settleEditor();
        await page.keyboard.press("End");
        await selectLast("unsent draf!");
      };
      await startWake();
      await listed("paused", "Waking");
      expect(await wake.count()).toBe(0);
      await listed("booting", "Waking");
      await listed("failed", "Failed");
      await listed("ready", "Awake");
      await checkDraft("unsent draf!");
      for (const outcome of ["success", "refusal"]) {
        await listed("paused", "Asleep");
        await startWake();
        await listed("requesting", "Waking");
        await listed(outcome, outcome === "success" ? "Awake" : "Failed");
        await checkDraft("unsent draf!");
      }
      expect(pane.prompts).toHaveLength(0);
    } finally {
      await browser.close();
      await pane.close();
    }
  }, 300_000);
});
