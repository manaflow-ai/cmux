// cmux-web-test-timeout: 600
// Real Chromium + WebKit regression tests for the floating response-annotation popover UX:
// 1. Clicking outside, clicking `Annotation N ×`, clicking preview card `🗑️`, and `Escape`
//    all dismiss/cancel/delete cleanly even when a draft comment is typed (never stuck or swallowed).
// 2. Typing Shift+Enter, soft-wrapped continuous text, pasting, and deleting lines back to 1 line
//    resize smoothly from the anchored edge with zero vertical/horizontal text jump.
import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("annotation-popover-ux-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`annotation-popover-ux: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("annotation popover UX", () => test("browsers", () => {}));
    return;
  }
  const browsers: Browser[] = [];
  afterAll(async () => {
    for (const browser of browsers) await browser.close();
  });

  const openNewAnnotation = (page: Page) =>
    page.evaluate(async () => {
      const frames = async (n: number) => {
        for (let i = 0; i < n; i++) await window.cmuxPaintFrame();
      };
      const until = async (ready: () => boolean) => {
        for (let i = 0; i < 600 && !ready(); i++) await window.cmuxPaintFrame();
        return ready();
      };
      const settled = () =>
        Array.from(
          document.querySelectorAll(".cv-annotation-marker, .cv-annotation-editor, .cv-annotation-toolbar"),
        ).every((el) => el.getAnimations().every((animation) => animation.playState !== "running"));
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      scroller.scrollTop = (scroller.scrollHeight - scroller.clientHeight) / 2;
      await frames(6);
      const box = scroller.getBoundingClientRect();
      const mid = box.top + box.height * 0.45;
      const rows = Array.from(document.querySelectorAll<HTMLElement>(".acpmux-row.acpmux-assistant"));
      const row = rows.sort(
        (a, b) => Math.abs(a.getBoundingClientRect().top - mid) - Math.abs(b.getBoundingClientRect().top - mid),
      )[0];
      const walker = document.createTreeWalker(row.querySelector(".acpmux-markdown") ?? row, NodeFilter.SHOW_TEXT);
      let text = walker.nextNode() as Text | null;
      while (text && text.data.trim().length < 12) text = walker.nextNode() as Text | null;
      if (!text) return "no text";
      const range = document.createRange();
      const start = text.data.search(/\S/);
      range.setStart(text, start);
      range.setEnd(text, start + 10);
      document.getSelection()!.removeAllRanges();
      document.getSelection()!.addRange(range);
      document.dispatchEvent(new Event("selectionchange"));
      await until(() => Boolean(document.querySelector(".cv-annotation-toolbar__button")) && settled());
      const button = document.querySelector<HTMLElement>(".cv-annotation-toolbar__button");
      if (!button) return "no toolbar";
      button.click();
      await until(() => Boolean(document.querySelector(".cv-annotation-editor")) && settled());
      return document.querySelector(".cv-annotation-editor") ? "ok" : "no editor";
    });

  const waitClosed = (page: Page) =>
    page.evaluate(async () => {
      for (let i = 0; i < 120 && document.querySelector(".cv-annotation-editor"); i++) await window.cmuxPaintFrame();
      return !document.querySelector(".cv-annotation-editor");
    });

  const waitSettled = (page: Page) =>
    page.evaluate(async () => {
      for (let i = 0; i < 180; i++) {
        await window.cmuxPaintFrame();
        const busy = Array.from(document.querySelectorAll(".cv-annotation-editor, .cv-annotation-editor__body")).some(
          (el) => el.getAnimations().some((a) => a.playState === "running"),
        );
        if (!busy) break;
      }
    });

  for (const [engine, type] of engines)
    test(`${engine}: dismiss (outside click, chip ×, preview 🗑️, Escape) and smooth resize (Shift+Enter, soft-wrap, delete)`, async () => {
      const browser = await type.launch({ headless: true });
      browsers.push(browser);
      const pane = await papercutPane(() => browser, { turns: 20, running: false });
      try {
        const page = await pane.open({ width: 900, height: 760 });
        await installPaintedFrames(page);
        await page.waitForFunction(() => document.body.innerText.includes("Answer 20:"));
        const shots = process.env.CMUX_TEST_ARTIFACTS;

        // ---- Part 1: Smooth resize & zero text jump ----
        expect(await openNewAnnotation(page)).toBe("ok");
        await waitSettled(page);

        const measure = () =>
          page.evaluate(() => {
            const editor = document.querySelector<HTMLElement>(".cv-annotation-editor")!;
            const body = document.querySelector<HTMLElement>(".cv-annotation-editor__body")!;
            const field = document.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
            const rect = editor.getBoundingClientRect();
            return {
              anchor: editor.dataset.anchor,
              top: rect.top,
              bottom: rect.bottom,
              height: rect.height,
              fieldHeight: field.getBoundingClientRect().height,
              scrollTop: field.scrollTop,
              scrollLeft: field.scrollLeft,
              editorScrollTop: editor.scrollTop,
              bodyScrollTop: body.scrollTop,
            };
          });

        const initial = await measure();
        const anchorEdge = (m: Awaited<ReturnType<typeof measure>>) => (m.anchor === "bottom" ? m.bottom : m.top);
        const expectedEdge = anchorEdge(initial);

        const assertSmoothStep = async (action: () => Promise<void>) => {
          await action();
          const samples = await page.evaluate(async () => {
            const out: Array<{
              anchor: string | undefined;
              top: number;
              bottom: number;
              height: number;
              scrollTop: number;
              scrollLeft: number;
              editorScrollTop: number;
              bodyScrollTop: number;
            }> = [];
            for (let i = 0; i < 16; i++) {
              await window.cmuxPaintFrame();
              const editor = document.querySelector<HTMLElement>(".cv-annotation-editor")!;
              const body = document.querySelector<HTMLElement>(".cv-annotation-editor__body")!;
              const field = document.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
              const rect = editor.getBoundingClientRect();
              out.push({
                anchor: editor.dataset.anchor,
                top: rect.top,
                bottom: rect.bottom,
                height: rect.height,
                scrollTop: field.scrollTop,
                scrollLeft: field.scrollLeft,
                editorScrollTop: editor.scrollTop,
                bodyScrollTop: body.scrollTop,
              });
            }
            return out;
          });
          for (const sample of samples) {
            const edge = sample.anchor === "bottom" ? sample.bottom : sample.top;
            expect(Math.abs(edge - expectedEdge)).toBeLessThanOrEqual(1);
            expect(sample.scrollTop).toBe(0);
            expect(sample.scrollLeft).toBe(0);
            expect(sample.editorScrollTop).toBe(0);
            expect(sample.bodyScrollTop).toBe(0);
          }
          await waitSettled(page);
          return measure();
        };

        // Soft-wrapped continuous text ("shifted text"): no horizontal scrollLeft, smooth growth.
        const wrapped = await assertSmoothStep(async () => {
          await page.keyboard.type("soft wrapped annotation text that flows cleanly onto a second line");
        });
        expect(wrapped.height).toBeGreaterThan(initial.height);
        if (shots && engine === "chromium") await page.screenshot({ path: `${shots}/after-soft-wrap-multiline.png` });

        // Shift+Enter onto another line: stationary anchored edge, zero scrollTop jump.
        const shifted = await assertSmoothStep(async () => {
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.type("line after shift enter");
        });
        expect(shifted.height).toBeGreaterThan(wrapped.height);

        // Delete back to 1 line: smooth collapse without jumping anchored edge.
        const collapsed = await assertSmoothStep(async () => {
          await page.keyboard.press(process.platform === "darwin" ? "Meta+a" : "Control+a");
          await page.keyboard.type("short");
        });
        expect(Math.abs(collapsed.height - initial.height)).toBeLessThanOrEqual(1);

        // ---- Part 2: Dismiss & cancel via outside click, chip ×, preview card 🗑️, and Escape ----
        // 1. Drafted popover + outside empty background click -> closes immediately & preserves draft.
        await page.mouse.click(12, 12);
        expect(await waitClosed(page)).toBe(true);
        expect(await page.locator(".cv-annotation-chip").count()).toBe(1);
        if (shots && engine === "chromium") await page.screenshot({ path: `${shots}/after-outside-click-closed.png` });
        await page.locator(".cv-annotation-chip__remove").click();
        await page.waitForFunction(() => !document.querySelector(".cv-annotation-chip"));

        // 2. Drafted popover ("fff\n") + click `Annotation N ×` -> closes AND deletes immediately.
        expect(await openNewAnnotation(page)).toBe("ok");
        await page.keyboard.type("fff");
        await page.keyboard.press("Shift+Enter");
        await waitSettled(page);
        if (shots && engine === "chromium") await page.screenshot({ path: `${shots}/after-popover-draft.png` });
        await page.locator(".cv-annotation-chip__remove").click();
        expect(await waitClosed(page)).toBe(true);
        await page.waitForFunction(() => !document.querySelector(".cv-annotation-chip"));
        expect(await page.locator(".cv-annotation-marker").count()).toBe(0);

        // 3. Drafted popover ("fff\n") + hover chip -> click preview card `🗑️` -> closes AND deletes immediately.
        expect(await openNewAnnotation(page)).toBe("ok");
        await page.keyboard.type("fff");
        await page.keyboard.press("Shift+Enter");
        await waitSettled(page);
        await page.locator(".cv-annotation-chip").hover();
        await page.locator(".cv-annotation-list__action[data-action=\x27delete\x27]").waitFor({ state: "visible" });
        if (shots && engine === "chromium") await page.screenshot({ path: `${shots}/after-preview-card-open.png` });
        await page.locator(".cv-annotation-list__action[data-action=\x27delete\x27]").click();
        expect(await waitClosed(page)).toBe(true);
        await page.waitForFunction(() => !document.querySelector(".cv-annotation-chip"));
        expect(await page.locator(".cv-annotation-marker").count()).toBe(0);

        // 4. Drafted popover + Escape -> cancels and removes annotation immediately.
        expect(await openNewAnnotation(page)).toBe("ok");
        await page.keyboard.type("cancel me");
        await page.keyboard.press("Escape");
        expect(await waitClosed(page)).toBe(true);
        await page.waitForFunction(() => !document.querySelector(".cv-annotation-chip"));
        expect(await page.locator(".cv-annotation-marker").count()).toBe(0);

        await page.close();
      } finally {
        await pane.close();
      }
    });
});
