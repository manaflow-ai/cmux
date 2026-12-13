// cmux-web-test-timeout: 600
// Leo, 2026-12-10: "but as for 79066 the same is true of the post-highlight Add to chat thing it needs to also
// follow": the selection toolbar is drawn in the same scroller layer, tested below the same way.
// Leo, 2026-12-09, on a reply annotation's numbered marker: "this annotation thing is it possible to make it
// follow hte scroll a little more without regressing perf?"
//
// The marker is drawn inside the transcript's scroller (AnnotationOverlay `useScrollerLayers`), so the
// scroller moves it with its words: after a scroll it sits on them in the very next painted frame, and no
// script restyles it while the chat scrolls. Before, it was drawn fixed over the page and placed again from
// a scroll listener, a frame or more behind the words.
//
// The papercut chat (support/papercutChat.ts) through the pane's dev entry; real Chromium and WebKit. Off
// this host: cmux-ci test --setup playwright -- 'cd webviews && CMUX_BROWSER_TESTS=1 bun test
// test/annotation-marker-scroll-browser.test.ts'.
import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("annotation-marker-scroll-browser.test.ts", async () => {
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
      console.warn(`annotation-marker-scroll: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("annotation marker scroll", () => test("browsers", () => {}));
    return;
  }
  const browsers: Browser[] = [];
  afterAll(async () => {
    for (const browser of browsers) await browser.close();
  });

  // A reply near the middle of the window: its first ten characters annotated (toolbar, then a press on
  // the reply keeps it), and a reference dot put in its row where the marker sits, so the dot rides
  // with the words.
  const annotate = (page: Page) =>
    page.evaluate(async () => {
      // Painted frames, not wall-clock time: `until` waits for its state, `settled` for the scroller and
      // every finite animation to hold still over three painted frames.
      const until = async (ready: () => unknown) => {
        for (let frame = 0; frame < 300 && !ready(); frame += 1) await window.cmuxPaintFrame();
      };
      const settled = async () => {
        const moving = () =>
          document
            .getAnimations()
            .some(
              (animation) =>
                animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
            );
        let last = "";
        for (let held = 0, frame = 0; held < 3 && frame < 300; frame += 1) {
          await window.cmuxPaintFrame();
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
          const now = `${scroller?.scrollTop}:${scroller?.scrollHeight}`;
          held = now === last && !moving() ? held + 1 : 0;
          last = now;
        }
      };
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      scroller.scrollTop = (scroller.scrollHeight - scroller.clientHeight) / 2;
      await settled();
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
      await until(() => document.querySelector(".cv-annotation-toolbar__button"));
      const button = document.querySelector<HTMLElement>(".cv-annotation-toolbar__button");
      if (!button) return "no toolbar";
      button.click();
      await settled();
      row.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, button: 0 }));
      await settled();
      const rects = Array.from(range.getClientRects()).filter((rect) => rect.width && rect.height);
      const rowBox = row.getBoundingClientRect();
      const dot = document.createElement("div");
      dot.id = "annotation-scroll-ref";
      Object.assign(dot.style, {
        position: "absolute",
        width: "6px",
        height: "6px",
        left: `${Math.max(...rects.map((rect) => rect.right)) - rowBox.left - 3}px`,
        top: `${Math.min(...rects.map((rect) => rect.top)) - rowBox.top - 12.5 - 3}px`,
      });
      row.appendChild(dot);
      document.getSelection()!.removeAllRanges();
      await until(() => document.querySelector(".cv-annotation-marker"));
      return document.querySelector(".cv-annotation-marker") ? "ok" : "no marker";
    });

  // Scrolls by `by` px, then reads the marker's offset from the dot in the next painted frame, and counts
  // the marker's restyles over the scroll.
  const scrollBy = (page: Page, by: number) =>
    page.evaluate(
      (by) =>
        new Promise<{ offset: number; restyles: number; moved: number }>((resolve) => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          let restyles = 0;
          const watch = new MutationObserver((records) => {
            for (const record of records) if ((record.target as Element).closest?.(".cv-annotation-marker")) restyles++;
          });
          watch.observe(document.body, { subtree: true, attributes: true, attributeFilter: ["style"] });
          const from = scroller.scrollTop;
          scroller.scrollTop = from + by;
          void window.cmuxPaintFrame().then(() => {
            const marker = document.querySelector(".cv-annotation-marker")!.getBoundingClientRect();
            const dot = document.getElementById("annotation-scroll-ref")!.getBoundingClientRect();
            watch.disconnect();
            resolve({
              offset: Math.round((marker.top + marker.height / 2 - (dot.top + dot.height / 2)) * 10) / 10,
              restyles,
              moved: scroller.scrollTop - from,
            });
          });
        }),
      by,
    );

  // Leo, 2026-12-10: "the post-highlight Add to chat thing it needs to also follow". A selection in a reply
  // near the middle, its toolbar shown, and a reference dot in the row where the toolbar's bottom centre sits.
  const select = (page: Page) =>
    page.evaluate(async () => {
      // Painted frames, not wall-clock time: `until` waits for its state, `settled` for the scroller and
      // every finite animation to hold still over three painted frames.
      const until = async (ready: () => unknown) => {
        for (let frame = 0; frame < 300 && !ready(); frame += 1) await window.cmuxPaintFrame();
      };
      const settled = async () => {
        const moving = () =>
          document
            .getAnimations()
            .some(
              (animation) =>
                animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
            );
        let last = "";
        for (let held = 0, frame = 0; held < 3 && frame < 300; frame += 1) {
          await window.cmuxPaintFrame();
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
          const now = `${scroller?.scrollTop}:${scroller?.scrollHeight}`;
          held = now === last && !moving() ? held + 1 : 0;
          last = now;
        }
      };
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      scroller.scrollTop = (scroller.scrollHeight - scroller.clientHeight) / 2;
      await settled();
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
      await until(() => document.querySelector(".cv-annotation-toolbar"));
      const toolbar = document.querySelector<HTMLElement>(".cv-annotation-toolbar");
      if (!toolbar) return "no toolbar";
      const own = toolbar.getBoundingClientRect();
      const rowBox = row.getBoundingClientRect();
      const dot = document.createElement("div");
      dot.id = "annotation-toolbar-ref";
      Object.assign(dot.style, {
        position: "absolute",
        width: "6px",
        height: "6px",
        left: `${own.left + own.width / 2 - rowBox.left - 3}px`,
        top: `${own.bottom - rowBox.top - 3}px`,
      });
      row.appendChild(dot);
      await window.cmuxPaintFrame();
      return "ok";
    });

  const scrollToolbar = (page: Page, by: number) =>
    page.evaluate(
      (by) =>
        new Promise<{ offset: number; restyles: number; moved: number }>((resolve) => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          let restyles = 0;
          const watch = new MutationObserver((records) => {
            for (const record of records)
              if ((record.target as Element).closest?.(".cv-annotation-toolbar-anchor")) restyles++;
          });
          watch.observe(document.body, { subtree: true, attributes: true, attributeFilter: ["style"] });
          const from = scroller.scrollTop;
          scroller.scrollTop = from + by;
          void window.cmuxPaintFrame().then(() => {
            const own = document.querySelector(".cv-annotation-toolbar")!.getBoundingClientRect();
            const dot = document.getElementById("annotation-toolbar-ref")!.getBoundingClientRect();
            watch.disconnect();
            resolve({
              offset: Math.round((own.bottom - (dot.top + dot.height / 2)) * 10) / 10,
              restyles,
              moved: scroller.scrollTop - from,
            });
          });
        }),
      by,
    );

  // An open comment editor on a reply near the middle of the window, and a reference dot in its row
  // where the editor's bottom centre sits, so the dot rides with the words.
  const openEditor = (page: Page) =>
    page.evaluate(async () => {
      const until = async (ready: () => unknown) => {
        for (let frame = 0; frame < 300 && !ready(); frame += 1) await window.cmuxPaintFrame();
      };
      const settled = async () => {
        const moving = () =>
          document
            .getAnimations()
            .some(
              (animation) =>
                animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
            );
        let last = "";
        for (let held = 0, frame = 0; held < 3 && frame < 300; frame += 1) {
          await window.cmuxPaintFrame();
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
          const now = `${scroller?.scrollTop}:${scroller?.scrollHeight}`;
          held = now === last && !moving() ? held + 1 : 0;
          last = now;
        }
      };
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      scroller.scrollTop = (scroller.scrollHeight - scroller.clientHeight) / 2;
      await settled();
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
      await until(() => document.querySelector(".cv-annotation-toolbar__button"));
      const button = document.querySelector<HTMLElement>(".cv-annotation-toolbar__button");
      if (!button) return "no toolbar";
      button.click();
      await until(() => document.querySelector(".cv-annotation-editor"));
      await settled();
      const editor = document.querySelector<HTMLElement>(".cv-annotation-editor");
      if (!editor) return "no editor";
      const own = editor.getBoundingClientRect();
      const rowBox = row.getBoundingClientRect();
      const dot = document.createElement("div");
      dot.id = "annotation-editor-ref";
      Object.assign(dot.style, {
        position: "absolute",
        width: "6px",
        height: "6px",
        left: `${own.left + own.width / 2 - rowBox.left - 3}px`,
        top: `${own.bottom - rowBox.top - 3}px`,
      });
      row.appendChild(dot);
      await window.cmuxPaintFrame();
      return "ok";
    });

  const scrollEditor = (page: Page, by: number) =>
    page.evaluate(
      (by) =>
        new Promise<{ offset: number; restyles: number; moved: number }>((resolve) => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          let restyles = 0;
          const watch = new MutationObserver((records) => {
            for (const record of records)
              if ((record.target as Element).closest?.(".cv-annotation-editor-anchor")) restyles++;
          });
          watch.observe(document.body, { subtree: true, attributes: true, attributeFilter: ["style"] });
          const from = scroller.scrollTop;
          scroller.scrollTop = from + by;
          void window.cmuxPaintFrame().then(() => {
            const own = document.querySelector(".cv-annotation-editor")!.getBoundingClientRect();
            const dot = document.getElementById("annotation-editor-ref")!.getBoundingClientRect();
            watch.disconnect();
            resolve({
              offset: Math.round((own.bottom - (dot.top + dot.height / 2)) * 10) / 10,
              restyles,
              moved: scroller.scrollTop - from,
            });
          });
        }),
      by,
    );

  for (const [engine, type] of engines)
    test(`${engine}: the open comment editor rides the scroll with its words, no script per frame`, async () => {
      const browser = await type.launch({ headless: true });
      browsers.push(browser);
      const pane = await papercutPane(() => browser, { turns: 40, running: false });
      try {
        const page = await pane.open({ width: 900, height: 760 });
        await page.waitForFunction(() => document.body.innerText.includes("Answer 40:"));
        expect(await openEditor(page)).toBe("ok");
        const rest = await scrollEditor(page, 0);
        const steps: { offset: number; restyles: number; moved: number }[] = [];
        for (const by of [60, 60, -90, 45, -75]) steps.push(await scrollEditor(page, by));
        expect(steps.every((step) => Math.abs(step.moved) > 0)).toBe(true);
        expect(steps.map((step) => Math.abs(step.offset - rest.offset) <= 0.5)).toEqual(steps.map(() => true));
        expect(steps.reduce((sum, step) => sum + step.restyles, 0)).toBe(0);
        expect(await page.evaluate(() => Boolean(document.querySelector(".acpmux-scroll .cv-annotation-editor")))).toBe(
          true,
        );
        await page.close();
      } finally {
        await pane.close();
      }
    });

  for (const [engine, type] of engines)
    test(`${engine}: the selection's Add to chat toolbar rides the scroll with its words, no script per frame`, async () => {
      const browser = await type.launch({ headless: true });
      browsers.push(browser);
      const pane = await papercutPane(() => browser, { turns: 40, running: false });
      try {
        const page = await pane.open({ width: 900, height: 760 });
        await page.waitForFunction(() => document.body.innerText.includes("Answer 40:"));
        expect(await select(page)).toBe("ok");
        const rest = await scrollToolbar(page, 0);
        const steps: { offset: number; restyles: number; moved: number }[] = [];
        for (const by of [60, 60, -90, 45, -75]) steps.push(await scrollToolbar(page, by));
        expect(steps.every((step) => Math.abs(step.moved) > 0)).toBe(true);
        expect(steps.map((step) => Math.abs(step.offset - rest.offset) <= 0.5)).toEqual(steps.map(() => true));
        expect(steps.reduce((sum, step) => sum + step.restyles, 0)).toBe(0);
        expect(
          await page.evaluate(() => Boolean(document.querySelector(".acpmux-scroll .cv-annotation-toolbar"))),
        ).toBe(true);
        await page.close();
      } finally {
        await pane.close();
      }
    });

  for (const [engine, type] of engines)
    test(`${engine}: a reply's annotation marker rides the scroll with its words, no script per frame`, async () => {
      const browser = await type.launch({ headless: true });
      browsers.push(browser);
      const pane = await papercutPane(() => browser, { turns: 40, running: false });
      try {
        const page = await pane.open({ width: 900, height: 760 });
        await page.waitForFunction(() => document.body.innerText.includes("Answer 40:"));
        expect(await annotate(page)).toBe("ok");
        const rest = await scrollBy(page, 0);
        const steps: { offset: number; restyles: number; moved: number }[] = [];
        for (const by of [60, 60, -90, 45, -75]) steps.push(await scrollBy(page, by));
        expect(steps.every((step) => Math.abs(step.moved) > 0)).toBe(true);
        expect(steps.map((step) => Math.abs(step.offset - rest.offset) <= 0.5)).toEqual(steps.map(() => true));
        expect(steps.reduce((sum, step) => sum + step.restyles, 0)).toBe(0);
        await page.close();
      } finally {
        await pane.close();
      }
    });
});
