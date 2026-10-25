// Leo, 2026-10-24: "we ought to be able to drag and reorder images if we're seeing the non-inline
// attachment composer". A staged chip dragged along the strip moves there (composer/stripReorder.ts),
// and the prompt sends its attachments in the strip's order; Option-Left/Right move a focused chip.
// The page is the pane's dev entry with the in-page mock transport.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-attach-reorder.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-attach-reorder: skipping (run `bunx playwright install chromium`)");
    describe.skip("reordering attachments", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  async function newChat(colorScheme: "light" | "dark" = "light"): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: 900, height: 640 }, colorScheme });
    await page.addInitScript(() => {
      Object.assign(window, {
        webkit: {
          messageHandlers: {
            agentSession: { postMessage: async () => ({ ok: true, value: null }) },
          },
        },
        cmuxAcpmuxActions: {
          ready: async () => ({ protocolVersion: 1, transport: "mock", newSession: true }),
        },
      });
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/`);
    await page.locator(".acpmux-composer-prompt").waitFor();
    return page;
  }

  /// Pastes three PNGs 300, 400 and 500 px wide, as one ⌘V of copied images.
  const pasteThree = (page: Page) =>
    page.evaluate(async () => {
      const data = new DataTransfer();
      for (const width of [300, 400, 500]) {
        const canvas = document.createElement("canvas");
        canvas.width = width;
        canvas.height = 200;
        const context = canvas.getContext("2d")!;
        context.fillStyle = `hsl(${width}, 60%, 50%)`;
        context.fillRect(0, 0, width, 200);
        const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
        data.items.add(new File([blob], `Shot ${width}.png`, { type: "image/png" }));
      }
      const target = document.querySelector(".acpmux-composer-prompt [contenteditable]")!;
      target.dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
    });

  /// The staged images' widths, in the strip's order (each chip is named for its width).
  const order = (page: Page) =>
    page.evaluate(() =>
      [...document.querySelectorAll<HTMLImageElement>(".acpmux-attachment-image img")].map(
        (img) => /Shot (\d+)/.exec(img.alt)?.[1] ?? img.alt,
      ),
    );

  async function staged(page: Page) {
    await page.locator(".acpmux-composer-prompt [contenteditable]").click();
    await pasteThree(page);
    await page.waitForFunction(() => {
      const images = [...document.querySelectorAll<HTMLImageElement>(".acpmux-attachment-image img")];
      return images.length === 3 && images.every((img) => img.complete && img.naturalWidth > 0);
    });
    expect(await order(page)).toEqual(["300", "400", "500"]);
  }

  // Leo, 2026-10-24: "we ought to be able to drag and reorder images if we're seeing the non-inline
  // attachment composer".
  test("dragging a chip past another moves it, and the drag opens nothing", async () => {
    const page = await newChat();
    await staged(page);
    const chips = page.locator(".acpmux-attachment-image");
    const first = (await chips.nth(0).boundingBox())!;
    const last = (await chips.nth(2).boundingBox())!;
    await page.mouse.move(first.x + first.width / 2, first.y + first.height / 2);
    await page.mouse.down();
    await page.mouse.move(first.x + first.width / 2 + 10, first.y + first.height / 2, { steps: 3 });
    await page.mouse.move(last.x + last.width - 4, last.y + last.height / 2, { steps: 12 });
    // The chip being dragged lifts.
    expect(
      await page
        .locator(".acpmux-attachment-slot[data-dragging] .acpmux-attachment")
        .evaluate((chip) => getComputedStyle(chip).transform),
    ).not.toBe("none");
    await page.mouse.up();
    expect(await order(page)).toEqual(["400", "500", "300"]);
    expect(await page.locator(".acpmux-attachment-slot[data-dragging]").count()).toBe(0);
    // Assistive technology hears where it went.
    expect(await page.locator(".acpmux-attachments output[aria-live]").textContent()).toBe(
      "Shot 300.png moved to 3 of 3",
    );
    // The press that ended the drag opened no viewer.
    expect(await page.locator(".acpmux-image-viewer, [role=dialog]").count()).toBe(0);
    await page.close();
  });

  test("Option-Left and Option-Right move the focused chip", async () => {
    const page = await newChat();
    await staged(page);
    await page.locator(".acpmux-attachment-image .acpmux-attachment-open").nth(0).focus();
    await page.keyboard.press("Alt+ArrowRight");
    expect(await order(page)).toEqual(["400", "300", "500"]);
    await page.keyboard.press("Alt+ArrowRight");
    expect(await order(page)).toEqual(["400", "500", "300"]);
    await page.keyboard.press("Alt+ArrowLeft");
    expect(await order(page)).toEqual(["400", "300", "500"]);
    await page.close();
  });

  test("a plain click on a chip still opens it", async () => {
    const page = await newChat();
    await staged(page);
    await page.locator(".acpmux-attachment-image .acpmux-attachment-open").nth(1).click();
    await page.locator("[role=dialog]").first().waitFor();
    expect(await order(page)).toEqual(["300", "400", "500"]);
    await page.close();
  });

  /// Drags staged chip `from` to just inside chip `to`'s right edge, pressing at `grab` (its middle).
  async function drag(page: Page, from: number, to: number, grab?: { x: number; y: number }) {
    const chips = page.locator(".acpmux-attachment-image");
    const start = (await chips.nth(from).boundingBox())!;
    const end = (await chips.nth(to).boundingBox())!;
    const x = grab?.x ?? start.x + start.width / 2;
    const y = grab?.y ?? start.y + start.height / 2;
    await page.mouse.move(x, y);
    await page.mouse.down();
    await page.mouse.move(x + 10, y, { steps: 3 });
    await page.mouse.move(end.x + end.width - 4, y, { steps: 12 });
    await page.mouse.up();
  }

  test("the prompt sends its images in the order they were dragged into", async () => {
    const page = await newChat();
    // What the page asks the in-page acpmux: the same module instance the app imported.
    await page.evaluate(async () => {
      const { MockAcpmuxSocket } = await import(/* @vite-ignore */ `${location.origin}/mock.ts`);
      const sent: unknown[] = [];
      const send = MockAcpmuxSocket.prototype.send;
      MockAcpmuxSocket.prototype.send = function (this: unknown, raw: string) {
        const message = JSON.parse(raw);
        if (message.method === "session/prompt") sent.push(message.params);
        return send.call(this, raw);
      };
      Object.assign(window, { sentPrompts: sent });
    });
    await staged(page);
    await drag(page, 0, 2);
    expect(await order(page)).toEqual(["400", "500", "300"]);
    await page.locator(".acpmux-composer-prompt [contenteditable]").click();
    await page.keyboard.type("in this order");
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => (window as any).sentPrompts.length === 1);
    const images = await page.evaluate(() =>
      ((window as any).sentPrompts[0].prompt as { type: string; name?: string }[])
        .filter((block) => block.type === "image")
        .map((block) => block.name),
    );
    expect(images).toEqual(["Shot 400.png", "Shot 500.png", "Shot 300.png"]);
    await page.close();
  });

  test("a drag that starts on a chip's × moves it and removes nothing", async () => {
    const page = await newChat();
    await staged(page);
    const chip = page.locator(".acpmux-attachment-image").nth(0);
    await chip.hover();
    const remove = (await chip.locator(".acpmux-attachment-remove").boundingBox())!;
    await drag(page, 0, 2, { x: remove.x + remove.width / 2, y: remove.y + remove.height / 2 });
    expect(await order(page)).toEqual(["400", "500", "300"]);
    await page.close();
  });
});
