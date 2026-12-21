// cmux-web-test-timeout: 360
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// User-bubble and assistant-message hover actions must stay visible with zero dead pixels when
// moving pixel-by-pixel from the message across the vertical gap onto Copy — including pausing
// 500 ms inside the gap (past the 200 ms hover grace), on wide and short bubbles, across the
// bottom-right rounded corner and trailing --cv-action-inset overhang, above a zero-height empty
// sibling row (with occlusion-recovery), on hover-revealed assistant turn footers (even with the
// reply row gap target collapsed to 0), under data-transcript-timestamps="always", and clicking
// Copy must succeed.
import { expect, test } from "bun:test";
import { chromium, webkit, type BrowserType, type Page } from "playwright";
import { papercutPane, type PapercutStep } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("user-bubble-hover-gap.browser.test.ts", async () => {
  const FILE = "user-bubble-hover-gap.browser.test.ts";
  const GAP_DWELL_MS = 500;
  const GRACE_PROBE_MS = 120; // motion-allow: probe inside 200ms hover grace
  const HIDE_BY_MS = 700;

  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    if (await probeEngineOrSkip(FILE, engine[0], engine[1])) engines.push(engine);
  }
  if (engines.length === 0) return;

  const chunk = (text: string) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
  });

  const extra: PapercutStep[] = [
    // 1. Wide user prompt + assistant reply + steer + completion (non-final turn so turn footer is hover-revealed).
    ["mux", "user_message", { text: "What is wrong with shrinking the buttons?", promptId: "p-wide" }],
    ["mux", "turn_started", {}],
    ["in", "agent_message_chunk", chunk("The icons fold into the ellipsis before tab titles cut.")],
    ["mux", "user_message", { text: "ok", steer: true, promptId: "p-short" }],
    ["in", "agent_message_chunk", chunk("Done.")],
    ["mux", "turn_result", { status: "completed" }],
    // 2. Quiet turn (empty zero-height turnSummary directly below user prompt) then another prompt + reply.
    ["mux", "user_message", { text: "Quiet turn prompt above empty footer", promptId: "p-quiet" }],
    ["mux", "turn_started", {}],
    ["mux", "turn_result", { status: "completed" }],
    ["mux", "user_message", { text: "Follow-up after quiet turn", promptId: "p-after" }],
    ["mux", "turn_started", {}],
    ["in", "agent_message_chunk", chunk("Final assistant answer for turn footer copy.")],
    ["mux", "turn_result", { status: "completed" }],
  ];

  async function installClipboardRecorder(page: Page) {
    await page.addInitScript(() => {
      const copied: string[] = [];
      (window as unknown as { __copied: string[] }).__copied = copied;
      const clipboard = {
        async write(items: ClipboardItem[]) {
          const text = await (await items[0]!.getType("text/plain")).text();
          copied.push(text);
        },
        async writeText(text: string) {
          copied.push(text);
        },
      };
      Object.defineProperty(navigator, "clipboard", { value: clipboard, configurable: true });
    });
  }

  async function settle(page: Page) {
    // fixed-wait: one rendered frame so hover updates before reading animations/style
    await page.waitForTimeout(34);
    await page.evaluate(() => {
      for (const a of document.getAnimations()) {
        if (a.playState === "finished" || !(a instanceof CSSTransition)) continue;
        a.finish();
      }
    });
  }

  async function advance(page: Page, ms: number) {
    // fixed-wait: one rendered frame before advancing virtual clock and CSS transitions
    await page.waitForTimeout(34);
    await page.evaluate(() => {
      for (const a of document.getAnimations()) if (a instanceof CSSTransition) a.pause();
    });
    await page.clock.runFor(ms);
    await page.evaluate((ms) => {
      for (const a of document.getAnimations()) {
        if (!(a instanceof CSSTransition)) continue;
        a.currentTime = ms;
      }
    }, ms);
  }

  async function probeGap(page: Page, promptText: string, x: number, y: number) {
    return page.evaluate(
      ([promptText, x, y]) => {
        const users = [...document.querySelectorAll<HTMLElement>(".cv-user")];
        const user = users.find((u) => u.querySelector(".cv-user__bubble")?.textContent?.trim() === promptText);
        if (!user) return { found: false, hovered: false, opacity: 0, btnOpacity: 0, hit: "" };
        const actions = user.querySelector<HTMLElement>(".cv-user__actions")!;
        const copySlot =
          actions.querySelector<HTMLElement>(".cv-message-footer-row > :not(.cv-user__time)") ??
          actions.querySelector<HTMLElement>(".cv-iconbtn")!;
        const hit = document.elementFromPoint(x, y);
        return {
          found: true,
          hovered: user.matches(":hover"),
          opacity: Number(getComputedStyle(actions).opacity),
          btnOpacity: Number(getComputedStyle(copySlot).opacity),
          hit: hit ? `${hit.tagName.toLowerCase()}.${String(hit.className).split(" ").slice(0, 3).join(".")}` : "null",
        };
      },
      [promptText, x, y] as const,
    );
  }

  for (const [engineName, engine] of engines) {
    test(`${engineName}: user bubbles and assistant footers keep hover rock-solid pixel-by-pixel across gap and Copy succeeds`, async () => {
      const browser = await engine.launch({ headless: true });
      const pane = await papercutPane(() => browser, {
        turns: 0,
        running: false,
        extra,
        ready: "text=Final assistant answer for turn footer copy.",
      });
      try {
        const page = await pane.open({ width: 1100, height: 1000 }, installClipboardRecorder);
        await page.clock.install();

        const failures: string[] = [];

        // 1. User prompt bubbles: wide, short, and quiet-turn (above zero-height empty turnSummary).
        for (const label of [
          "What is wrong with shrinking the buttons?",
          "ok",
          "Quiet turn prompt above empty footer",
        ]) {
          const user = page.locator(".cv-user").filter({ hasText: label }).first();
          await user.scrollIntoViewIfNeeded();
          const bubble = user.locator(".cv-user__bubble").first();
          const actions = user.locator(".cv-user__actions").first();
          const copyBtn = actions.locator("button[aria-label='Copy']").first();
          const bBox = (await bubble.boundingBox())!;
          const aBox = (await actions.boundingBox())!;
          const cBox = (await copyBtn.boundingBox())!;

          const xs = [
            { name: "actions-left", x: aBox.x + 8 },
            { name: "copy-center", x: cBox.x + cBox.width / 2 },
            { name: "bubble-right", x: bBox.x + bBox.width - 2 },
            { name: "actions-trailing", x: aBox.x + aBox.width - 2 },
          ];
          const yStart = Math.floor(bBox.y + bBox.height - 4);
          const yEnd = Math.ceil(cBox.y + cBox.height / 2);

          for (const { name, x } of xs) {
            await page.mouse.move(2, 2);
            await advance(page, HIDE_BY_MS);
            await page.mouse.move(bBox.x + bBox.width / 2, bBox.y + bBox.height / 2);
            await settle(page);
            for (let y = yStart; y <= yEnd; y += 1) {
              await page.mouse.move(x, y);
              await advance(page, GAP_DWELL_MS);
              const p = await probeGap(page, label, x, y);
              if (!p.hovered || p.opacity < 0.99) {
                failures.push(
                  `${engineName} "${label}" (${name} x=${x.toFixed(1)}, y=${y} [bubble.bottom=${(bBox.y + bBox.height).toFixed(1)}, actions.top=${aBox.y.toFixed(1)}]): hovered=${p.hovered} opacity=${p.opacity} hit=${p.hit}`,
                );
                break;
              }
            }
          }

          // Click Copy after walking across the gap and assert clipboard got the exact prompt text.
          await page.evaluate(() => {
            (window as unknown as { __copied: string[] }).__copied.length = 0;
          });
          await page.mouse.move(bBox.x + bBox.width / 2, bBox.y + bBox.height / 2);
          await settle(page);
          await page.mouse.move(cBox.x + cBox.width / 2, cBox.y + cBox.height / 2, { steps: 12 });
          await settle(page);
          await page.mouse.click(cBox.x + cBox.width / 2, cBox.y + cBox.height / 2);
          await settle(page);
          const copied = await page.evaluate(() => (window as unknown as { __copied: string[] }).__copied.slice());
          if (!copied.includes(label)) {
            failures.push(`${engineName} "${label}": clicking Copy copied ${JSON.stringify(copied)}`);
          }
        }

        // 2. Zero-height sibling occlusion recovery: hover the empty turnSummary gap below the quiet-turn
        //    prompt, then move straight onto Copy — the empty sibling row must NOT occlude Copy.
        {
          const label = "Quiet turn prompt above empty footer";
          const user = page.locator(".cv-user").filter({ hasText: label }).first();
          await user.scrollIntoViewIfNeeded();
          const aBox = (await user.locator(".cv-user__actions").first().boundingBox())!;
          const cBox = (await user.locator(".cv-user__actions button[aria-label='Copy']").first().boundingBox())!;
          await page.mouse.move(aBox.x - 40, aBox.y + aBox.height / 2);
          await advance(page, HIDE_BY_MS);
          await page.mouse.move(cBox.x + cBox.width / 2, cBox.y + cBox.height / 2);
          await settle(page);
          const p = await probeGap(page, label, cBox.x + cBox.width / 2, cBox.y + cBox.height / 2);
          if (!p.hovered || p.opacity < 0.99) {
            failures.push(
              `${engineName} quiet-turn occlusion recovery failed: hovered=${p.hovered} opacity=${p.opacity} hit=${p.hit}`,
            );
          }
        }

        // 3. Assistant message footer (non-final turn, hover-revealed .cv-turn-actions): even with
        //    the reply row's own gap target collapsed to 0, walking 1px-by-1px across the 8px
        //    --grid-gap-footer gap onto Copy must keep the footer visible at every pixel and Copy
        //    must succeed.
        {
          const assistantText = "Done.";
          const assistantRow = page.locator("article.acpmux-assistant").filter({ hasText: assistantText }).first();
          await assistantRow.scrollIntoViewIfNeeded();
          await assistantRow.evaluate((row) => {
            const gap = row.querySelector<HTMLElement>(":scope > .acpmux-row__gap");
            if (gap) {
              gap.style.height = "0px";
              gap.style.bottom = "0px";
            }
          });
          const footerRow = assistantRow.locator(
            "xpath=following-sibling::article[contains(@class,'acpmux-turnSummary')][1]",
          );
          const turnActions = footerRow.locator(".cv-turn-actions").first();
          const copyBtn = turnActions.locator("button[aria-label='Copy']").first();
          const rBox = (await assistantRow.boundingBox())!;
          const aBox = (await turnActions.boundingBox())!;
          const cBox = (await copyBtn.boundingBox())!;

          await page.mouse.move(2, 2);
          await advance(page, HIDE_BY_MS);
          await page.mouse.move(cBox.x + cBox.width / 2, rBox.y + rBox.height / 2);
          await settle(page);

          const yStart = Math.floor(rBox.y + rBox.height - 2);
          const yEnd = Math.ceil(cBox.y + cBox.height / 2);
          const x = cBox.x + cBox.width / 2;
          for (let y = yStart; y <= yEnd; y += 1) {
            await page.mouse.move(x, y);
            await advance(page, GAP_DWELL_MS);
            const p = await footerRow.evaluate(
              (row, [px, py]) => {
                const acts = row.querySelector<HTMLElement>(".cv-turn-actions")!;
                const hit = document.elementFromPoint(px, py);
                return {
                  hovered: row.matches(":hover") || row.hasAttribute("data-turn-revealed"),
                  opacity: Number(getComputedStyle(acts).opacity),
                  hit: hit
                    ? `${hit.tagName.toLowerCase()}.${String(hit.className).split(" ").slice(0, 3).join(".")}`
                    : "null",
                };
              },
              [x, y] as const,
            );
            if (!p.hovered || p.opacity < 0.99) {
              failures.push(
                `${engineName} assistant .cv-turn-actions (x=${x.toFixed(1)}, y=${y} [row.bottom=${(rBox.y + rBox.height).toFixed(1)}, actions.top=${aBox.y.toFixed(1)}]): hovered=${p.hovered} opacity=${p.opacity} hit=${p.hit}`,
              );
              break;
            }
          }

          await page.evaluate(() => {
            (window as unknown as { __copied: string[] }).__copied.length = 0;
          });
          await page.mouse.click(x, cBox.y + cBox.height / 2);
          await settle(page);
          const copied = await page.evaluate(() => (window as unknown as { __copied: string[] }).__copied.slice());
          if (!copied.some((s) => s.includes(assistantText))) {
            failures.push(`${engineName} assistant .cv-turn-actions Copy copied ${JSON.stringify(copied)}`);
          }
        }

        // 4. Under data-transcript-timestamps="always", buttons still honor the 200ms hover grace on slip.
        await page.evaluate(() => document.documentElement.setAttribute("data-transcript-timestamps", "always"));
        const wideUser = page
          .locator(".cv-user")
          .filter({ hasText: "What is wrong with shrinking the buttons?" })
          .first();
        await wideUser.scrollIntoViewIfNeeded();
        const bBox = (await wideUser.locator(".cv-user__bubble").first().boundingBox())!;
        const aBox = (await wideUser.locator(".cv-user__actions").first().boundingBox())!;
        await page.mouse.move(bBox.x + bBox.width / 2, bBox.y + bBox.height / 2);
        await settle(page);
        const slipX = Math.max(bBox.x + bBox.width, aBox.x + aBox.width) + 12;
        const slipY = aBox.y + aBox.height / 2;
        await page.mouse.move(slipX, slipY);
        await advance(page, GRACE_PROBE_MS);
        const duringGrace = await probeGap(page, "What is wrong with shrinking the buttons?", slipX, slipY);
        if (duringGrace.btnOpacity < 0.99) {
          failures.push(
            `${engineName} timestamps=always grace failed at ${GRACE_PROBE_MS}ms: btnOpacity=${duringGrace.btnOpacity}`,
          );
        }
        await advance(page, HIDE_BY_MS);
        const afterGrace = await probeGap(page, "What is wrong with shrinking the buttons?", slipX, slipY);
        if (afterGrace.btnOpacity > 0.01) {
          failures.push(
            `${engineName} timestamps=always stayed stuck at ${HIDE_BY_MS}ms: btnOpacity=${afterGrace.btnOpacity}`,
          );
        }

        console.log(`USER_BUBBLE_HOVER_GAP_${engineName}`, JSON.stringify({ failures }));
        expect(failures).toEqual([]);
      } finally {
        await pane.close();
        await browser.close();
      }
    }, 240_000);
  }
});
