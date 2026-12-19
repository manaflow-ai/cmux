// cmux-web-test-timeout: 240
// l10n-allow-file: gallery fixture labels, not shipped UI.
import { expect, test } from "bun:test";
import path from "node:path";
import { webkit } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { galleryStageServer } from "./support/galleryStageServer";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("chief-dock-hover.test.ts", async () => {
  if (!(await probeEngineOrSkip("chief-dock-hover.test.ts", "webkit", webkit))) return;

  test("Chief Dock actions reveal on hover without taking focus or moving the card text", async () => {
    const entry = "agent-pane.chief-dock";
    const params = { variant: "baseline", width: 720, height: 760, frame: "component" };
    const browser = await webkit.launch();
    try {
      const server = await galleryStageServer({
        configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
        warm: (vite) => warmGalleryFrame(vite, entry, { browser, params }),
      });
      try {
        const page = await browser.newPage({ viewport: { width: params.width, height: params.height } });
        const url = new URL(galleryFrame(entry, params), server.origin);
        url.pathname = server.framePath;
        await page.goto(url.href);
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        const card = page.locator(".acpmux-chief-card").filter({ hasText: "Prepare the release notes" });
        const main = card.locator(".acpmux-chief-card-main");
        const copy = card.locator(".acpmux-chief-card-copy");
        const controls = card.locator(".acpmux-chief-card-actions, .acpmux-chief-card-dismiss");
        const expectControls = async (shown: boolean) => {
          const states = await controls.evaluateAll(async (nodes) => {
            const transitions = nodes.flatMap((node) => node.getAnimations());
            await Promise.all(transitions.map((animation) => animation.finished));
            return nodes.map((node) => {
              const { opacity, pointerEvents } = getComputedStyle(node);
              return { opacity, pointerEvents };
            });
          });
          const state = shown ? { opacity: "1", pointerEvents: "auto" } : { opacity: "0", pointerEvents: "none" };
          expect(states).toEqual([state, state]);
        };

        await page.mouse.move(2, 2);
        const before = await copy.boundingBox();
        await expectControls(false);
        await main.hover();
        await expectControls(true);
        expect(await card.evaluate((node) => node.matches(":focus-within"))).toBe(false);
        expect(await copy.boundingBox()).toEqual(before);
        await card.locator(".acpmux-chief-card-action").click({ trial: true });
        await card.locator(".acpmux-chief-card-dismiss").click({ trial: true });
        await page.mouse.move(2, 2);
        await expectControls(false);

        await main.click({ button: "right" });
        await page.locator(".acpmux-chief-card-context-menu").waitFor();
        await page.mouse.move(2, 2);
        await expectControls(true);
        await page.keyboard.press("Escape");
        await page.locator(".acpmux-chief-card-context-menu").waitFor({ state: "hidden" });
        await main.focus();
        await expectControls(true);
      } finally {
        await server.close();
      }
    } finally {
      await browser.close();
    }
  }, 180_000);
});
