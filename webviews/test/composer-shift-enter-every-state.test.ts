// cmux-web-test-timeout: 300
// Lawrence, 2026-12-03: "shift enter in chat gui seems to be broken ... likely an edge case with the
// type of text i already have in the chat area like the > quote or bold". His draft: a literal `>`
// line, a bold line, an empty line; Ctrl-E to the bold line's end, then Shift-Return six times, and
// no line came.
//
// Shift-Return and Option-Return add a line at the caret in every composer state: that draft; each
// formatted block (quote, bold, italic, code, bullet and numbered list, heading, link, a mix) with
// the caret at the start, the middle and the end of its line; and while the field still holds a
// composition the browser never ended (a compositionend that did not reach the field). The line
// goes in at the caret (the prompt's plain text gains one line break there), the caret lands after
// it, and nothing is sent. composer-newline.test.ts covers caret placement and scrolling.
//
// Real Chromium and WebKit from Playwright, in CI's browser lane (never on a Mac):
// cmux-ci test --setup webviews -- 'cd webviews && CMUX_BROWSER_TESTS=1 bun test test/composer-shift-enter-every-state.test.ts'
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { COMPOSER_EDITOR, COMPOSER_MD_FIELD } from "../src/agent-session/acpmux/composerSelectors";

/** The prompt as plain text (blocks and breaks as `\n`), the caret's offset in it, prompts sent. */
type Seen = { text: string; caret: number; sent: number };

await requireBrowserLane("composer-shift-enter-every-state.test.ts", async () => {
  const LINE = "Plain Claude Code terminal, never GUI chat or acpmux (changed 5 times)";

  /** A formatted line, as Markdown the field takes, and a caret offset inside its formatted words. */
  const FORMATS: { name: string; markdown: string; middle: number }[] = [
    { name: "quote", markdown: "> quoted words here", middle: 7 },
    { name: "bold", markdown: "**bold words here**", middle: 5 },
    { name: "italic", markdown: "*italic words here*", middle: 7 },
    { name: "code", markdown: "`code words here`", middle: 5 },
    { name: "bullet list", markdown: "- listed words here", middle: 7 },
    { name: "numbered list", markdown: "1. numbered words here", middle: 9 },
    { name: "heading", markdown: "## heading words here", middle: 8 },
    { name: "link", markdown: "[linked words here](https://cmux.com)", middle: 7 },
    { name: "mixed", markdown: "> **bold** and *italic* with `code` and [a link](https://cmux.com)", middle: 12 },
  ];

  const KEYS = ["Shift+Enter", "Alt+Enter"] as const;
  setDefaultTimeout(240_000);
  const engines: [string, BrowserType][] = [];
  for (const [name, engine] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const)
    if (await probeEngineOrSkip("composer Shift-Return in every state", name, engine)) engines.push([name, engine]);
  if (!engines.length) return;
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  async function newChat(engine: string): Promise<Page> {
    const page = await browsers.get(engine)!.newPage({ viewport: { width: 760, height: 640 } });
    await page.addInitScript(() => {
      const sent: unknown[] = [];
      Object.assign(window, {
        __sent: sent,
        webkit: {
          messageHandlers: {
            agentSession: {
              postMessage: async (message: { method?: string; params?: unknown }) => {
                if (typeof message?.method === "string" && /prompt|send/i.test(message.method)) sent.push(message);
                return { ok: true, value: null };
              },
            },
          },
        },
        cmuxAcpmuxActions: { ready: async () => ({ protocolVersion: 1, transport: "mock", newSession: true }) },
      });
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/`);
    await page.locator(COMPOSER_EDITOR).waitFor();
    await page.locator(COMPOSER_EDITOR).click();
    return page;
  }

  const read = (page: Page): Promise<Seen> =>
    page.evaluate((fieldSelector) => {
      const field = (document.querySelector(fieldSelector) as HTMLElement & { acpmuxMarkdownField?: any })
        .acpmuxMarkdownField!;
      const prompt = field.text() as { value: string; selectionStart: number };
      return {
        text: prompt.value,
        caret: prompt.selectionStart,
        sent: ((window as unknown as { __sent: unknown[] }).__sent ?? []).length,
      };
    }, COMPOSER_MD_FIELD);

  /** Replaces the prompt with `markdown`, as a draft read back from the chat does. */
  const draft = (page: Page, markdown: string) =>
    page.evaluate(
      ([fieldSelector, value]) =>
        (
          document.querySelector(fieldSelector) as HTMLElement & { acpmuxMarkdownField?: any }
        ).acpmuxMarkdownField!.reset(value),
      [COMPOSER_MD_FIELD, markdown] as [string, string],
    );

  /** Puts the caret `offset` characters into a one-line prompt, by keys as a person does, and
   * waits until the field has read it from the page's selection. */
  async function caretAt(page: Page, offset: number | "end") {
    if (offset === "end") await page.keyboard.press("ControlOrMeta+End");
    else {
      await page.keyboard.press("ControlOrMeta+Home");
      for (let step = 0; step < offset; step++) await page.keyboard.press("ArrowRight");
    }
    await page.waitForFunction(
      ([fieldSelector, at]) => {
        const prompt = (
          document.querySelector(fieldSelector) as HTMLElement & { acpmuxMarkdownField?: any }
        ).acpmuxMarkdownField!.text() as { value: string; selectionStart: number };
        return prompt.selectionStart === (at === "end" ? prompt.value.length : at);
      },
      [COMPOSER_MD_FIELD, offset] as [string, number | "end"],
      { polling: 20, timeout: 5_000 },
    );
  }

  /** Presses `key` with the caret `at` characters in and checks one line break went in there and
   * the caret is after it. The caret is the one the test's keys put there: the field's own reads it
   * from the page's selection only at its next `selectionchange` (Chromium sends that later). */
  async function addsLine(page: Page, key: string, at: number) {
    const before = await read(page);
    await page.keyboard.press(key);
    const after = await read(page);
    const expected = `${before.text.slice(0, at)}\n${before.text.slice(at)}`;
    expect({ text: after.text, caret: after.caret }).toEqual({ text: expected, caret: at + 1 });
    expect(after.sent).toBe(before.sent);
  }

  /** Starts a composition on the field whose end never reaches it, as when the browser ended it
   * on a node the field no longer holds. */
  const strandComposition = (page: Page) =>
    page.evaluate((editorSelector) => {
      document
        .querySelector(editorSelector)!
        .dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true, data: "" }));
    }, COMPOSER_EDITOR);

  for (const [engine] of engines) {
    for (const key of KEYS) {
      describe(`${engine} ${key}`, () => {
        test("Lawrence's draft: a > line, a bold line, Ctrl-E to its end", async () => {
          const page = await newChat(engine);
          await page.keyboard.type(">", { delay: 5 });
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.press("ControlOrMeta+b");
          await page.keyboard.type(LINE, { delay: 1 });
          await page.keyboard.press("ControlOrMeta+b");
          await page.keyboard.press("Shift+Enter");
          expect((await read(page)).text).toBe(`>\n${LINE}\n`);
          await page.keyboard.press("ArrowUp");
          await page.keyboard.press("End");
          for (let press = 0; press < 3; press++) await addsLine(page, key, 2 + LINE.length + press);
          await page.close();
        });

        test("Lawrence's draft read back from the chat", async () => {
          const page = await newChat(engine);
          await draft(page, `\\>\n\n**${LINE}**\n\n<br />\n`);
          await caretAt(page, 2 + LINE.length);
          await addsLine(page, key, 2 + LINE.length);
          await page.close();
        });

        for (const format of FORMATS)
          test(`in a ${format.name} line, at its start, middle and end`, async () => {
            const page = await newChat(engine);
            for (const where of [0, format.middle, "end"] as const) {
              await draft(page, format.markdown);
              await caretAt(page, where);
              await addsLine(page, key, where === "end" ? (await read(page)).text.length : where);
            }
            await page.close();
          });

        test("after pasting an HTML table, exits the table onto a new line below it", async () => {
          const page = await newChat(engine);
          await page.evaluate((editorSelector) => {
            const target = document.querySelector<HTMLElement>(editorSelector)!;
            const data = new DataTransfer();
            data.setData(
              "text/html",
              "<table><thead><tr><th>Name</th><th>Role</th></tr></thead><tbody><tr><td>Ada</td><td>Engineer</td></tr></tbody></table>",
            );
            data.setData("text/plain", "Name\tRole\nAda\tEngineer");
            target.dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
          }, COMPOSER_EDITOR);
          await page.locator(`${COMPOSER_EDITOR} table`).waitFor({ timeout: 5_000 });
          const pasted = await read(page);
          expect(pasted.text).toBe("Name\nRole\nAda\nEngineer");
          // Caret sits at the end of the last table cell right after paste: key exits below the table.
          await addsLine(page, key, pasted.text.length);
          await page.keyboard.type("follow up", { delay: 5 });
          expect((await read(page)).text).toBe("Name\nRole\nAda\nEngineer\nfollow up");
          // A second press on the line below the table adds another blank line normally.
          await addsLine(page, key, "Name\nRole\nAda\nEngineer\nfollow up".length);
          // From a header cell when a non-empty paragraph follows, inserts a blank line below the table.
          await page.locator(`${COMPOSER_EDITOR} th`).first().click();
          await page.keyboard.press(key);
          await page.keyboard.type("between", { delay: 5 });
          const between = await read(page);
          expect(between.text).toBe("Name\nRole\nAda\nEngineer\nbetween\nfollow up\n");
          expect(between.sent).toBe(0);
          await page.close();
        });

        test("in a table that already has an empty line below it, moves into that line", async () => {
          const page = await newChat(engine);
          await draft(page, "| Name | Role |\n| --- | --- |\n| Ada | Engineer |\n\n");
          await page.locator(`${COMPOSER_EDITOR} td`).first().click();
          await page.keyboard.press(key);
          await page.keyboard.type("below", { delay: 5 });
          const after = await read(page);
          expect(after.text).toBe("Name\nRole\nAda\nEngineer\nbelow");
          expect(after.sent).toBe(0);
          await page.close();
        });

        test("while a composition the field never saw end is still open", async () => {
          const page = await newChat(engine);
          await page.keyboard.type(">", { delay: 5 });
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.press("ControlOrMeta+b");
          await page.keyboard.type(LINE, { delay: 1 });
          await page.keyboard.press("ControlOrMeta+b");
          await strandComposition(page);
          await addsLine(page, key, 2 + LINE.length);
          await addsLine(page, key, 3 + LINE.length);
          // Backspace (also a keymap key) takes one line back, and a typed word lands on the line.
          await page.keyboard.press("Backspace");
          expect((await read(page)).text).toBe(`>\n${LINE}\n`);
          await page.keyboard.type("next", { delay: 5 });
          expect((await read(page)).text).toBe(`>\n${LINE}\nnext`);
          await page.close();
        });

        test("a script's key during a live composition leaves it to the input method", async () => {
          const page = await newChat(engine);
          await page.keyboard.type("say ", { delay: 5 });
          await strandComposition(page);
          await page.keyboard.insertText("かな");
          const before = await read(page);
          // A page's own key (a popup's dismiss Escape, a probe's Return) is no sign the
          // composition ended.
          await page.evaluate(
            ([editorSelector, alt]) => {
              document.querySelector(editorSelector)!.dispatchEvent(
                new KeyboardEvent("keydown", {
                  key: "Enter",
                  code: "Enter",
                  shiftKey: !alt,
                  altKey: alt,
                  bubbles: true,
                  cancelable: true,
                }),
              );
            },
            [COMPOSER_EDITOR, key === "Alt+Enter"] as [string, boolean],
          );
          expect((await read(page)).text).toBe(before.text);
          // The person's own key after it: the line comes.
          await addsLine(page, key, before.text.length);
          await page.close();
        });
      });
    }
    // The field's flag (and the composer's) must end with ProseMirror's composition, or every list
    // that waits for a composition to end (emoji, /, @) stays shut.
    test(`${engine}: after a composition the field never saw end, typing still opens the emoji list`, async () => {
      const page = await newChat(engine);
      await page.keyboard.type("so ", { delay: 5 });
      await strandComposition(page);
      await page.keyboard.type(":plead", { delay: 5 });
      await page.locator("#acpmux-emoji-menu .acpmux-emoji-row").first().waitFor({ timeout: 5_000 });
      await page.close();
    });
  }
});
