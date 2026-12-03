// https://github.com/manaflow-ai/cmux/issues/66496: typing into a Cloud chat's composer drew its placeholder
// and the typed words over each other. The chat snapshot's prompt field (chatSnapshot/skeleton.ts) stays over
// the live composer after the copy goes, until the live editor is up (seconds in a Cloud chat); the live
// placeholder under it was hidden only if the field held text at the handover. In a real engine, with the
// page's own markdownField.css: real keys typed after the handover hide the live placeholder, emptying the
// field shows it, and the words go into the live prompt when its editor comes.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("chat-snapshot-live-placeholder.test.ts", async () => {
  setDefaultTimeout(60_000);
  const source = path.resolve(import.meta.dir, "../src/agent-session/acpmux");
  const work = mkdtempSync(path.join(tmpdir(), "chat-snapshot-placeholder-"));
  const entry = path.join(work, "entry.ts");
  writeFileSync(
    entry,
    `import { drawSkeleton } from ${JSON.stringify(path.join(source, "chatSnapshot/skeleton.ts"))};
import { handOverSkeleton } from ${JSON.stringify(path.join(source, "chatSnapshot/live.ts"))};
import { COMPOSER_READY_EVENT } from ${JSON.stringify(path.join(source, "composerFocus.ts"))};
Object.assign(window as any, { drawSkeleton, handOverSkeleton, COMPOSER_READY_EVENT });
`,
  );
  const built = await Bun.build({ entrypoints: [entry], format: "iife", target: "browser" });
  if (!built.success) throw new Error(built.logs.map(String).join("\n"));
  const script = await built.outputs[0]!.text();
  const css = readFileSync(path.join(source, "markdownField.css"), "utf8");
  const PROMPT =
    '<div class="acpmux-composer-prompt" style="position:relative;width:400px;height:48px">' +
    '<div class="acpmux-md-field"><span class="acpmux-md-placeholder">Ask anything</span>' +
    '<div class="acpmux-md-root"></div></div></div>';
  const html = `<!doctype html><html><head><style>body{margin:0;font:14px sans-serif}${css}</style></head>
<body><div id="root" style="position:absolute;left:20px;top:300px">${PROMPT}</div>
<cmux-chat-snapshot></cmux-chat-snapshot></body></html>`;

  const engines: [string, BrowserType][] = [
    ["chromium", chromium],
    ["webkit", webkit],
  ];
  for (const [name, engine] of engines) {
    describe(`chat snapshot's prompt field over the live composer (${name})`, () => {
      let browser: Browser;
      beforeAll(async () => {
        browser = await engine.launch({ headless: true });
      });
      afterAll(async () => {
        await browser?.close();
      });

      test("words typed while the field waits hide the live placeholder; the editor takes them", async () => {
        const page = await browser.newPage({ viewport: { width: 600, height: 500 } });
        await page.setContent(html);
        await page.addScriptTag({ content: script });
        // The copy in the snapshot host's shadow root, its prompt where the live one is; the field over it,
        // empty, then the copy goes and the field waits over the live prompt (no editor yet).
        await page.evaluate((prompt) => {
          const w = window as any;
          const shadow = document.querySelector("cmux-chat-snapshot")!.attachShadow({ mode: "open" });
          shadow.innerHTML = `<div style="position:fixed;left:20px;top:300px">${prompt}</div>`;
          const copyPrompt = shadow.querySelector<HTMLElement>(".acpmux-composer-prompt")!;
          w.drawSkeleton(document, shadow, copyPrompt);
          document.querySelector("cmux-chat-snapshot")!.remove();
          w.handOverSkeleton(document);
        }, PROMPT);
        const field = page.locator("[data-cmux-snapshot-skeleton]");
        expect(await field.count()).toBe(1);
        const placeholder = () =>
          page.evaluate(() => getComputedStyle(document.querySelector("#root .acpmux-md-placeholder")!).visibility);
        expect(await placeholder()).toBe("visible");
        await field.focus();
        await page.keyboard.type("hello");
        expect(await field.textContent()).toBe("hello");
        expect(await placeholder()).toBe("hidden");
        for (let i = 0; i < 5; i++) await page.keyboard.press("Backspace");
        expect(await placeholder()).toBe("visible");
        await page.keyboard.type("fix it");
        expect(await placeholder()).toBe("hidden");
        // The live editor comes up: the field goes and its words are typed into the live prompt.
        await page.evaluate(() => {
          const w = window as any;
          document.querySelector("#root .acpmux-md-root")!.innerHTML = '<div contenteditable="true"></div>';
          window.dispatchEvent(new Event(w.COMPOSER_READY_EVENT));
        });
        expect(await field.count()).toBe(0);
        expect(await page.evaluate(() => document.documentElement.hasAttribute("data-cmux-snapshot-typed"))).toBe(
          false,
        );
        expect(await page.locator('#root [contenteditable="true"]').textContent()).toBe("fix it");
        await page.close();
      });
    });
  }
  afterAll(() => rmSync(work, { recursive: true, force: true }));
});
