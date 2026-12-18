// cmux-web-test-timeout: 300
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// User-bubble hover actions must stay visible with zero dead pixels when moving slowly from the
// bubble into the gap above `just now [copy] [edit] [fork]` — including pausing 500 ms inside the
// gap (past the 200 ms hover grace), on both wide and short bubbles, across the trailing
// --cv-action-inset overhang, while a turn is running (before-indicator), and under
// data-transcript-timestamps="always".
import { expect, test } from "bun:test";
import { chromium, type Page } from "playwright";
import { papercutPane, type PapercutStep } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("user-bubble-hover-gap.browser.test.ts", async () => {
  const FILE = "user-bubble-hover-gap.browser.test.ts";
  const GAP_DWELL_MS = 500;
  const GRACE_PROBE_MS = 120; // motion-allow: probe inside 200ms hover grace
  const HIDE_BY_MS = 700;

  if (!(await probeEngineOrSkip(FILE, "chromium", chromium))) return;

  const chunk = (text: string) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
  });

  const extra: PapercutStep[] = [
    ["mux", "user_message", { text: "What is wrong with shrinking the buttons?", promptId: "p-wide" }],
    ["mux", "turn_started", {}],
    ["in", "agent_message_chunk", chunk("The icons fold into the ellipsis before tab titles cut.")],
    ["mux", "turn_result", { status: "completed" }],
    ["mux", "user_message", { text: "ok", promptId: "p-short" }],
    ["mux", "turn_started", {}],
    ["in", "agent_message_chunk", chunk("Done.")],
    ["mux", "turn_result", { status: "completed" }],
  ];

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

  test("chromium: wide and short user bubbles keep hover rock-solid across the vertical gap (500ms dwell) and timestamps=always grace", async () => {
    const browser = await chromium.launch({ headless: true });
    const pane = await papercutPane(() => browser, {
      turns: 0,
      running: false,
      extra,
      ready: "text=Done.",
    });
    try {
      const page = await pane.open({ width: 1100, height: 900 });
      await page.clock.install();

      const failures: string[] = [];

      for (const label of ["What is wrong with shrinking the buttons?", "ok"]) {
        const user = page.locator(".cv-user").filter({ hasText: label }).first();
        await user.scrollIntoViewIfNeeded();
        const bubble = user.locator(".cv-user__bubble").first();
        const actions = user.locator(".cv-user__actions").first();
        const bBox = (await bubble.boundingBox())!;
        const aBox = (await actions.boundingBox())!;

        // 1. Hover bubble first
        await page.mouse.move(2, 2);
        await advance(page, HIDE_BY_MS);
        await page.mouse.move(bBox.x + bBox.width / 2, bBox.y + bBox.height / 2);
        await settle(page);

        // 2. Walk 1px-by-1px straight down across the vertical gap at multiple X coordinates
        // covering the full width of the action row (left side over "just now", middle over Copy/Edit,
        // and trailing right overhang over Fork/Bookmark).
        const xs = [
          { name: "actions-left", x: aBox.x + 8 },
          { name: "actions-mid", x: aBox.x + aBox.width / 2 },
          { name: "bubble-right", x: bBox.x + bBox.width - 2 },
          { name: "actions-trailing", x: aBox.x + aBox.width - 2 },
        ];
        const yStart = Math.floor(bBox.y + bBox.height);
        const yEnd = Math.ceil(aBox.y + aBox.height / 2);

        for (const { name, x } of xs) {
          // Move inside bubble first, then step down through every pixel of the gap and dwell 500ms.
          await page.mouse.move(bBox.x + bBox.width / 2, bBox.y + bBox.height / 2);
          await settle(page);
          for (let y = yStart; y <= yEnd; y += 1) {
            await page.mouse.move(x, y);
            await advance(page, GAP_DWELL_MS);
            const p = await probeGap(page, label, x, y);
            if (!p.hovered || p.opacity < 0.99) {
              failures.push(
                `"${label}" (${name} x=${x.toFixed(1)}, y=${y} [bubble.bottom=${(bBox.y + bBox.height).toFixed(1)}, actions.top=${aBox.y.toFixed(1)}]): hovered=${p.hovered} opacity=${p.opacity} hit=${p.hit}`,
              );
              break;
            }
          }
        }
      }

      // 3. Under data-transcript-timestamps="always", buttons still honor the 200ms hover grace on slip.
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
      // Slip just past the right end of the action row and hold for 120ms (inside 200ms grace).
      const slipX = Math.max(bBox.x + bBox.width, aBox.x + aBox.width) + 12;
      const slipY = aBox.y + aBox.height / 2;
      await page.mouse.move(slipX, slipY);
      await advance(page, GRACE_PROBE_MS);
      const duringGrace = await probeGap(page, "What is wrong with shrinking the buttons?", slipX, slipY);
      if (duringGrace.btnOpacity < 0.99) {
        failures.push(`timestamps=always grace failed at ${GRACE_PROBE_MS}ms: btnOpacity=${duringGrace.btnOpacity}`);
      }
      await advance(page, HIDE_BY_MS);
      const afterGrace = await probeGap(page, "What is wrong with shrinking the buttons?", slipX, slipY);
      if (afterGrace.btnOpacity > 0.01) {
        failures.push(`timestamps=always stayed stuck at ${HIDE_BY_MS}ms: btnOpacity=${afterGrace.btnOpacity}`);
      }

      console.log("USER_BUBBLE_HOVER_GAP", JSON.stringify({ failures }));
      expect(failures).toEqual([]);
    } finally {
      await pane.close();
      await browser.close();
    }
  }, 180_000);
});
