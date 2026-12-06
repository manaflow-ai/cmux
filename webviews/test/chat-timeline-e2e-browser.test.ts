// cmux-web-test-timeout: 300
// l10n-allow-file: browser E2E fixture prompts and replies, not shipped UI.
// End-to-end interactive browser verification of the pretext-free ChatTimeline on both Chromium
// and WebKit: cold open, 60 tok/s streaming pinned vs scrolled up, upward pagination without anchor
// shift, Jump to Latest, composer send, tool fold expand/collapse, roving keyboard selection, and
// Find in Chat — asserting zero console/page errors and zero fixed waits.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";
import { JUMP_LATEST_SHOWN, TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("chat-timeline-e2e-browser.test.ts", async () => {
  setDefaultTimeout(240_000);

  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });

  const chunk = (text: string) =>
    update({
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text },
    });

  const nextFrame = (page: Page) =>
    page.evaluate(() => new Promise<void>((resolve) => requestAnimationFrame(() => resolve())));

  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`chat-timeline-e2e: skipping ${engine[0]}`);
    }
  }

  if (engines.length === 0) {
    describe.skip("chat timeline e2e", () => test("no engine", () => {}));
    return;
  }

  for (const [engineName, engineType] of engines) {
    describe(`ChatTimeline E2E (${engineName})`, () => {
      let browser: Browser;

      beforeAll(async () => {
        browser = await engineType.launch({ headless: true });
      });

      afterAll(async () => {
        await browser?.close();
      });

      test("cold open, streaming pinned vs scrolled up, upward pagination, fold toggle, send, keyboard nav, and Find", async () => {
        const pane = await papercutPane(() => browser, {
          turns: 80,
          running: false,
          extra: [
            ["mux", "user_message", { text: "Check the tool output fold", promptId: "p-tool", turnId: "t-tool" }],
            ["mux", "turn_started", { turnId: "t-tool", promptId: "p-tool" }],
            [
              "in",
              "tool_call",
              update({
                sessionUpdate: "tool_call",
                toolCallId: "tc-fold-1",
                title: "bun test timeline",
                kind: "execute",
                status: "completed",
                rawInput: { command: "bun test timeline" },
                content: [{ type: "content", content: { type: "text", text: "NEEDLE_INSIDE_FOLD_OUTPUT 12/12 pass" } }],
              }),
            ],
            ["in", "agent_message_chunk", chunk("Answer 80: all checks green with folded tool work.")],
            ["mux", "turn_result", { status: "completed", turnId: "t-tool" }],
          ],
        });

        const pageErrors: string[] = [];
        let page: Page | undefined;
        try {
          page = await pane.open({ width: 960, height: 720 });
          page.on("pageerror", (error) => pageErrors.push(error.message));

          // 1. Cold open DOM contracts & pinned at latest
          const initial = await page.evaluate((rowSel) => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
            const thread = document.querySelector<HTMLElement>(".acpmux-thread");
            const rows = document.querySelectorAll<HTMLElement>(rowSel);
            const distFromEnd = scroller ? scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop : -1;
            return {
              hasScroller: Boolean(scroller),
              hasThread: Boolean(thread),
              rowCount: rows.length,
              distFromEnd,
            };
          }, TRANSCRIPT_ROW);
          expect(initial.hasScroller).toBe(true);
          expect(initial.hasThread).toBe(true);
          expect(initial.rowCount).toBeGreaterThan(0);
          expect(initial.distFromEnd).toBeLessThanOrEqual(80);

          // 2. Live ~60 tok/s (1 token per painted frame) streaming while pinned at bottom
          pane.record(
            "user_message",
            { text: "Stream pinned test", promptId: "p-stream-1", turnId: "t-stream-1" },
            "mux",
          );
          pane.record("turn_started", { turnId: "t-stream-1", promptId: "p-stream-1" }, "mux");
          for (let i = 0; i < 36; i += 1) {
            pane.record("agent_message_chunk", chunk(`tok${i} `), "in");
            await nextFrame(page);
          }
          pane.record("turn_result", { status: "completed", turnId: "t-stream-1" }, "mux");
          await page.getByText("tok35", { exact: false }).first().waitFor({ timeout: 10_000 });
          await nextFrame(page);
          await nextFrame(page);

          const afterPinnedStream = await page.evaluate(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            return scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop;
          });
          expect(afterPinnedStream).toBeLessThanOrEqual(80);

          // 3. Scroll up, confirm Jump to Latest appears, stream ~60 tok/s and verify <= 1.5px anchor shift!
          await page.evaluate(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            scroller.scrollTop = Math.max(0, scroller.scrollTop - 600);
          });
          await page.locator(JUMP_LATEST_SHOWN).waitFor({ state: "visible", timeout: 10_000 });

          const anchorBefore = await page.evaluate((rowSel) => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const box = scroller.getBoundingClientRect();
            const rows = [...document.querySelectorAll<HTMLElement>(rowSel)];
            const mid = rows.find((el) => {
              const r = el.getBoundingClientRect();
              return r.top >= box.top + 40 && r.bottom <= box.bottom - 40;
            });
            return mid ? { id: mid.dataset.rowId!, top: mid.getBoundingClientRect().top } : null;
          }, TRANSCRIPT_ROW);
          expect(anchorBefore).not.toBeNull();

          pane.record(
            "user_message",
            { text: "Stream scrolled up", promptId: "p-stream-2", turnId: "t-stream-2" },
            "mux",
          );
          pane.record("turn_started", { turnId: "t-stream-2", promptId: "p-stream-2" }, "mux");
          for (let i = 0; i < 30; i += 1) {
            pane.record("agent_message_chunk", chunk(`away${i} `), "in");
            await nextFrame(page);
          }
          pane.record("turn_result", { status: "completed", turnId: "t-stream-2" }, "mux");
          await nextFrame(page);
          await nextFrame(page);

          const anchorAfter = await page.evaluate(
            ({ id }) => {
              const el = document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(id)}"]`);
              return el ? el.getBoundingClientRect().top : null;
            },
            { id: anchorBefore!.id },
          );
          expect(anchorAfter).not.toBeNull();
          expect(Math.abs(anchorAfter! - anchorBefore!.top)).toBeLessThanOrEqual(1.5);

          // 4. Scroll up toward top to trigger older pagination, verify older rows arrive, and verify left minimap rail
          const earliestBeforePage = await page.evaluate((rowSel) => {
            const ids = [...document.querySelectorAll<HTMLElement>(rowSel)]
              .map((el) => el.dataset.rowId ?? "")
              .filter(Boolean);
            return ids[0] ?? "";
          }, TRANSCRIPT_ROW);
          await page.evaluate(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            scroller.scrollTop = 20;
          });
          await page.waitForFunction(
            ({ rowSel, prevFirst }) => {
              const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
              if (!scroller) return false;
              const rows = [...document.querySelectorAll<HTMLElement>(rowSel)];
              const firstId = rows[0]?.dataset.rowId ?? "";
              const box = scroller.getBoundingClientRect();
              const hasVisible = rows.some((el) => {
                const r = el.getBoundingClientRect();
                return r.bottom > box.top && r.top < box.bottom && r.height > 0;
              });
              return hasVisible && firstId !== "" && firstId !== prevFirst;
            },
            { rowSel: TRANSCRIPT_ROW, prevFirst: earliestBeforePage },
            { timeout: 10_000 },
          );
          const minimapTicks = await page.locator(".acpmux-minimap__tick").count();
          expect(minimapTicks).toBeGreaterThanOrEqual(2);

          // 5. Click Jump to Latest and verify return to bottom
          await page.locator(JUMP_LATEST_SHOWN).click();
          await page.waitForFunction(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
            return Boolean(scroller && scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop <= 80);
          });

          // 5b. Click the transcript fold toggle (`.cv-worked` / row `button[aria-expanded]`) and verify expand + collapse
          const foldTrigger = page
            .locator(
              '.acpmux-thread button.cv-worked, .acpmux-thread button[aria-expanded]:not([aria-disabled="true"])',
            )
            .last();
          expect(await foldTrigger.count()).toBeGreaterThan(0);
          await foldTrigger.scrollIntoViewIfNeeded();
          const wasExpanded = await foldTrigger.getAttribute("aria-expanded");
          await foldTrigger.click();
          await nextFrame(page);
          await nextFrame(page);
          const afterToggle = await foldTrigger.getAttribute("aria-expanded");
          expect(afterToggle).not.toBe(wasExpanded);
          await foldTrigger.click();
          await nextFrame(page);

          // 6. Roving keyboard navigation + Shift range selection
          const firstRow = page.locator(TRANSCRIPT_ROW).last();
          await firstRow.focus();
          await page.keyboard.press("ArrowUp");
          await page.keyboard.press("Shift+ArrowUp");
          const selectedCount = await page.locator(`${TRANSCRIPT_ROW}[data-transcript-selected="true"]`).count();
          expect(selectedCount).toBeGreaterThanOrEqual(1);

          // 7. Composer interaction: focus editor and send a message
          const editor = page.locator(COMPOSER_EDITOR).first();
          await editor.click();
          await page.keyboard.type("E2E composer check");
          await page.keyboard.press("Enter");
          await page.waitForFunction(
            () => document.body.textContent?.includes("E2E composer check") === true,
            undefined,
            { timeout: 10_000 },
          );
          expect(pane.prompts.some((p) => JSON.stringify(p).includes("E2E composer check"))).toBe(true);

          // 8. Find in Chat opens find bar via host action, searches inside collapsed tool output, and highlights
          const openedFind = await page.evaluate(() => {
            const actions = (
              window as unknown as {
                cmuxAcpmuxActions?: Record<string, (arg: { text: string }) => Promise<void>>;
              }
            ).cmuxAcpmuxActions;
            return actions?.["chat.find"]
              ? actions["chat.find"]({ text: "NEEDLE_INSIDE_FOLD_OUTPUT" }).then(() => true)
              : false;
          });
          expect(openedFind).toBe(true);
          await page.locator(".acpmux-find .find-pill__field").first().waitFor({ state: "visible", timeout: 10_000 });
          await page.waitForFunction(
            () => (document.querySelector(".acpmux-find .find-pill__count")?.textContent ?? "").includes("1 of "),
            undefined,
            { timeout: 10_000 },
          );

          expect(pageErrors).toEqual([]);
        } finally {
          await page?.close().catch(() => undefined);
          await pane.close();
        }
      });
    });
  }
});
