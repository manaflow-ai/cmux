// Browser regression for the real 20-message agent-message fixtures. The compact row is a
// disclosure in its own right: its whole line is clickable, keyboard accessible, and keeps nested
// actions out of that toggle. Opening uses the landed no-fade path, so the body starts opaque while
// its height moves (IncomingMessageCard.tsx and MessageCard.tsx).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-message-folding-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-message-folding-browser: skipping (run `bunx playwright install chromium`)");
    describe.skip("agent-message folding", () => test("chromium", () => {}));
    return;
  }

  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, "agent-pane.incoming-message", {
      browser,
      params: { variant: "20-message-burst" },
    });
    await warmGalleryFrame(vite, "agent-pane.incoming-message", {
      browser,
      params: { variant: "20-sent-messages" },
    });
  });

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const open = async (variant: string): Promise<Page> => {
    const page = await browser!.newPage({ viewport: { width: 960, height: 720 } });
    const port = (vite!.httpServer!.address() as { port: number }).port;
    await page.goto(`http://127.0.0.1:${port}${galleryFrame("agent-pane.incoming-message", { variant })}`);
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
    await page.waitForFunction(() => document.querySelectorAll(".cv-agentmsg-group").length === 1);
    return page;
  };

  const openingOpacities = (page: Page, selector: string) =>
    page.locator(selector).evaluate((node) =>
      node
        .getAnimations()
        .flatMap((animation) => animation.effect?.getKeyframes() ?? [])
        .map((frame) => frame.opacity)
        .filter((opacity): opacity is number | string => opacity !== undefined),
    );

  test("received burst folds, opens by pointer or keyboard, and keeps child controls independent", async () => {
    const page = await open("20-message-burst");
    const group = page.locator(".cv-agentmsg-group");
    expect(await group.innerText()).toContain("20 messages from");
    expect(await group.getAttribute("aria-expanded")).toBe("false");
    expect(await page.locator(".cv-received").count()).toBe(0);

    await group.click();
    await page.waitForFunction(() => document.querySelectorAll(".cv-received").length === 20);
    expect(await group.getAttribute("aria-expanded")).toBe("true");
    expect(await page.locator(".cv-received__line").count()).toBe(20);
    expect(await page.locator(".cv-received .cv-user__time").count()).toBe(20);
    expect(await page.locator(".cv-received-actions button").count()).toBeGreaterThanOrEqual(20);

    // The same whole group row is keyboard accessible and restores the compact projection.
    await group.focus();
    await group.press("Enter");
    await page.waitForFunction(() => document.querySelectorAll(".cv-received").length === 0);
    expect(await group.getAttribute("aria-expanded")).toBe("false");
    await group.press(" ");
    await page.waitForFunction(() => document.querySelectorAll(".cv-received").length === 20);

    const first = page.locator(".cv-received").first();
    const toggle = first.locator(".cv-received__toggle");
    // Clicking the line's icon area toggles the row, while opening has no opacity fade.
    await first.locator(".cv-received__line").click({ position: { x: 6, y: 12 } });
    await page.waitForFunction(() => document.querySelector('.cv-received__toggle[aria-expanded="true"]') !== null);
    const opacities = await openingOpacities(page, ".cv-received .cv-fold");
    expect(opacities.every((opacity) => Number(opacity) === 1)).toBe(true);

    // A nested action is outside the disclosure hit target and does not close the open row.
    await first.locator(".cv-received-actions button").first().click();
    expect(await toggle.getAttribute("aria-expanded")).toBe("true");
    await toggle.press("Enter");
    await page.waitForFunction(() => document.querySelector('.cv-received__toggle[aria-expanded="true"]') === null);
    await page.close();
  });

  test("sent burst names recipients, restores 20 MessageCards, and keeps Copy outside the toggle", async () => {
    const page = await open("20-sent-messages");
    const group = page.locator(".cv-agentmsg-group");
    expect(await group.innerText()).toContain("20 messages to");
    expect(await group.innerText()).toContain("lane-1");
    expect(await group.getAttribute("aria-expanded")).toBe("false");
    expect(await page.locator(".cv-message").count()).toBe(0);

    await group.focus();
    await group.press(" ");
    await page.waitForFunction(() => document.querySelectorAll(".cv-message").length === 20);
    expect(await group.getAttribute("aria-expanded")).toBe("true");
    expect(await page.locator(".cv-message .cv-agentmsg__toggle").count()).toBe(20);
    expect(await page.locator(".cv-sent-actions button").count()).toBeGreaterThanOrEqual(20);

    const first = page.locator(".cv-message").first();
    const toggle = first.locator(".cv-agentmsg__toggle");
    await first.locator(".cv-agentmsg__line").click({ position: { x: 6, y: 12 } });
    await page.waitForFunction(() => document.querySelector('.cv-message .cv-agentmsg__toggle[aria-expanded="true"]') !== null);
    const opacities = await openingOpacities(page, ".cv-message .cv-fold");
    expect(opacities.every((opacity) => Number(opacity) === 1)).toBe(true);

    await first.locator(".cv-sent-actions button").first().click();
    expect(await toggle.getAttribute("aria-expanded")).toBe("true");
    await toggle.press(" ");
    await page.waitForFunction(() => document.querySelector('.cv-message .cv-agentmsg__toggle[aria-expanded="true"]') === null);
    await page.close();
  });
});
