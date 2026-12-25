// cmux-web-test-timeout: 360
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Regression test for inner/steered user messages directly above a "Worked for ..." row, quiet-turn
// empty turnSummary rows, and zero-height hidden acpmux-user rows:
// - Approaching the footer zone (age + Copy) from below or beside without first crossing the bubble
//   must immediately reveal and hit-test the action bar (never occluded at rest by a following
//   zero-height hidden/empty row's .acpmux-row__gap).
// - Clicking Copy must copy the steered message and must NOT break the 200ms hover grace via stale
//   mouse :focus-within on the Copy button.
// - Slipping off Copy into the surrounding gap (even when owned by a following zero-height empty
//   row's .acpmux-row__gap) must honor the 200ms hover grace and still hide by 700ms.
import { expect, test } from "bun:test";
import { chromium, webkit, type BrowserType, type Page } from "playwright";
import { papercutPane, type PapercutStep } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("inner-message-hover-copy.browser.test.ts", async () => {
  const FILE = "inner-message-hover-copy.browser.test.ts";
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

  const T0 = Date.UTC(2026, 9, 19, 9, 10, 0);
  const chunk = (text: string, messageId?: string) => ({
    method: "session/update",
    params: {
      sessionId: "agent-1",
      update: {
        sessionUpdate: "agent_message_chunk",
        ...(messageId ? { messageId } : {}),
        content: { type: "text", text },
      },
    },
  });
  const tool = (id: string, title: string, atStart: number, atEnd: number): PapercutStep[] => [
    [
      "in",
      "tool_call",
      {
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: {
            sessionUpdate: "tool_call",
            toolCallId: id,
            title,
            kind: "execute",
            status: "in_progress",
            rawInput: { command: title },
          },
        },
      },
      atStart,
    ],
    [
      "in",
      "tool_call_update",
      {
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: {
            sessionUpdate: "tool_call_update",
            toolCallId: id,
            status: "completed",
            rawOutput: { stdout: "ok\n", exit_code: 0 },
            content: [{ type: "content", content: { type: "text", text: "ok\n" } }],
          },
        },
      },
      atEnd,
    ],
  ];

  const CARRIED_STEER = "im not seeing gemini agy subagent chatter/messages from parent";
  const READ_STEER = "check the subagent stream after reload";
  const QUIET_PROMPT = "quiet prompt directly above blank turnSummary";

  const extra: PapercutStep[] = [
    // 1. Carried inner/steered user message above Worked for.
    ["mux", "user_message", { text: "Investigate subagent chatter", promptId: "p-a", turnId: "t-a" }, T0],
    ["mux", "turn_started", { promptId: "p-a", turnId: "t-a" }, T0],
    ...tool("t-1", "ls -la", T0 + 1_000, T0 + 8_000),
    ["mux", "user_message", { text: CARRIED_STEER, promptId: "p-carried", steer: true, turnId: "t-a" }, T0 + 9_000],
    ["mux", "turn_end", { stopReason: "end_turn", turnId: "t-a" }, T0 + 10_000],
    ["mux", "turn_result", { status: "completed", turnId: "t-a" }, T0 + 10_000],
    [
      "mux",
      "turn_started",
      { promptId: "p-carried", turnId: "t-b", carried: { fromTurnId: "t-a", promptIds: ["p-carried"] } },
      T0 + 11_000,
    ],
    ...tool("t-2", "rg subagent_chatter", T0 + 12_000, T0 + 356_000),
    ["in", "agent_message_chunk", chunk("Found the parent relay filter.", "m-b"), T0 + 357_000],
    ["mux", "turn_end", { stopReason: "end_turn", turnId: "t-b" }, T0 + 358_000],
    ["mux", "turn_result", { status: "completed", turnId: "t-b" }, T0 + 358_000],

    // 2. Quiet turn: user prompt directly above a zero-height blank turnSummary (data-empty-row="true")
    //    whose .acpmux-row__gap spans the 32px gap under the user prompt.
    ["mux", "user_message", { text: QUIET_PROMPT, promptId: "p-quiet", turnId: "t-q" }, T0 + 380_000],
    ["mux", "turn_started", { promptId: "p-quiet", turnId: "t-q" }, T0 + 380_000],
    ["mux", "turn_result", { status: "completed", turnId: "t-q" }, T0 + 381_000],

    // 3. Mid-turn read steer directly above its own "Worked for ..." fold.
    ["mux", "user_message", { text: "Verify stream reconnect", promptId: "p-c", turnId: "t-c" }, T0 + 400_000],
    ["mux", "turn_started", { promptId: "p-c", turnId: "t-c" }, T0 + 400_000],
    ["in", "agent_message_chunk", chunk("Checking reconnect path now.", "m-c1"), T0 + 402_000],
    ["mux", "user_message", { text: READ_STEER, promptId: "p-read", steer: true, turnId: "t-c" }, T0 + 405_000],
    ["mux", "steer_read", { promptId: "p-read", turnId: "t-c" }, T0 + 406_000],
    ...tool("t-3", "bun test reconnect", T0 + 407_000, T0 + 440_000),
    ["in", "agent_message_chunk", chunk("Reconnect stream looks healthy.", "m-c2"), T0 + 442_000],
    ["mux", "turn_end", { stopReason: "end_turn", turnId: "t-c" }, T0 + 443_000],
    ["mux", "turn_result", { status: "completed", turnId: "t-c" }, T0 + 443_000],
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

  async function probe(page: Page, label: string, x: number, y: number) {
    return page.evaluate(
      ([text, px, py]) => {
        const user = [...document.querySelectorAll<HTMLElement>(".cv-user")].find((el) =>
          el.textContent?.includes(text),
        )!;
        const actions = user.querySelector<HTMLElement>(".cv-user__actions")!;
        const hit = document.elementFromPoint(px, py);
        const stack = document
          .elementsFromPoint(px, py)
          .slice(0, 6)
          .map((el) => {
            const row = el.closest("article.acpmux-row");
            const rid = row?.getAttribute("data-row-id") ?? "";
            const z = row ? getComputedStyle(row).zIndex : "";
            return `${el.tagName.toLowerCase()}.${String(el.className).split(" ").slice(0, 2).join(".")}[row=${rid},z=${z}]`;
          });
        return {
          hovered: user.matches(":hover"),
          opacity: Number(getComputedStyle(actions).opacity),
          underActions: Boolean(hit && actions.contains(hit)),
          hit: hit
            ? `${hit.tagName.toLowerCase()}.${String(hit.className).split(" ").slice(0, 3).join(".")}[row=${hit.closest("article.acpmux-row")?.getAttribute("data-row-id") ?? ""}]`
            : "null",
          stack,
        };
      },
      [label, x, y] as const,
    );
  }

  for (const [engineName, engine] of engines) {
    test(`${engineName}: inner/steered user messages above Worked-for and empty sibling rows reveal Copy from below/beside and honor hover grace`, async () => {
      const browser = await engine.launch({ headless: true });
      const pane = await papercutPane(() => browser, {
        turns: 1,
        running: false,
        extra,
        ready: "text=Reconnect stream looks healthy.",
      });
      try {
        const page = await pane.open({ width: 1100, height: 1000 }, installClipboardRecorder);
        await page.clock.install();

        const failures: string[] = [];

        for (const label of [CARRIED_STEER, QUIET_PROMPT, READ_STEER]) {
          const user = page.locator(".cv-user").filter({ hasText: label }).first();
          await user.scrollIntoViewIfNeeded();
          const bBox = (await user.locator(".cv-user__bubble").first().boundingBox())!;
          const aBox = (await user.locator(".cv-user__actions").first().boundingBox())!;
          const cBox = (await user.locator(".cv-user__actions button[aria-label='Copy']").first().boundingBox())!;
          const copyX = cBox.x + cBox.width / 2;
          const copyY = cBox.y + cBox.height / 2;

          // 1. Hover bubble -> move away below onto Worked-for/next row -> approach Copy straight
          //    from BELOW without crossing the bubble.
          await page.mouse.move(bBox.x + bBox.width / 2, bBox.y + bBox.height / 2);
          await settle(page);
          await page.mouse.move(copyX, aBox.y + aBox.height + 16);
          await advance(page, HIDE_BY_MS);
          await page.mouse.move(copyX, copyY);
          await settle(page);
          const fromBelow = await probe(page, label, copyX, copyY);
          if (!fromBelow.hovered || fromBelow.opacity < 0.99 || !fromBelow.underActions) {
            failures.push(
              `${engineName} "${label}" approach from below failed: hovered=${fromBelow.hovered} opacity=${fromBelow.opacity} underActions=${fromBelow.underActions} hit=${fromBelow.hit} stack=${JSON.stringify(fromBelow.stack)}`,
            );
          }
          // Click Copy (leaves mouse :focus on the Copy button — must NOT kill hover grace!).
          await page.evaluate(() => {
            (window as unknown as { __copied: string[] }).__copied.length = 0;
          });
          await page.mouse.click(copyX, copyY);
          await settle(page);
          const copiedBelow = await page.evaluate(() => (window as unknown as { __copied: string[] }).__copied.slice());
          if (!copiedBelow.includes(label)) {
            failures.push(`${engineName} "${label}" click Copy from below copied ${JSON.stringify(copiedBelow)}`);
          }

          // 2. Move away to the left of the footer zone -> approach Copy from BESIDE without crossing bubble.
          await page.mouse.move(aBox.x - 40, copyY);
          await advance(page, HIDE_BY_MS);
          await page.mouse.move(copyX, copyY);
          await settle(page);
          const fromBeside = await probe(page, label, copyX, copyY);
          if (!fromBeside.hovered || fromBeside.opacity < 0.99 || !fromBeside.underActions) {
            failures.push(
              `${engineName} "${label}" approach from beside failed: hovered=${fromBeside.hovered} opacity=${fromBeside.opacity} underActions=${fromBeside.underActions} hit=${fromBeside.hit} stack=${JSON.stringify(fromBeside.stack)}`,
            );
          }

          // 3. Hover grace on slip AFTER clicking Copy: slip 12px left of the bubble/footer into the
          //    gap and verify it stays shown at 120ms (inside 200ms hover grace) and hides by 700ms.
          await page.mouse.move(copyX, copyY);
          await settle(page);
          const slipX = Math.min(bBox.x, aBox.x) - 12;
          await page.mouse.move(slipX, copyY);
          await advance(page, GRACE_PROBE_MS);
          const duringGrace = await probe(page, label, slipX, copyY);
          if (duringGrace.opacity < 0.99) {
            failures.push(
              `${engineName} "${label}" hover grace snapped off at ${GRACE_PROBE_MS}ms on slip to (${slipX.toFixed(0)}, ${copyY.toFixed(0)}): opacity=${duringGrace.opacity} hit=${duringGrace.hit}`,
            );
          }
          await advance(page, HIDE_BY_MS);
          const afterGrace = await probe(page, label, slipX, copyY);
          if (afterGrace.opacity > 0.01) {
            failures.push(
              `${engineName} "${label}" hover grace stayed stuck at ${HIDE_BY_MS}ms: opacity=${afterGrace.opacity}`,
            );
          }
        }

        // 4. Zero-height hidden acpmux-user sibling row (e.g. a mounted hidden carried-steer or
        //    blank user row containing only .acpmux-row__gap spanning the 32px gap directly under
        //    the steered user message): must have resting z-index 0 (never inheriting acpmux-user's
        //    --layer-raised), must never occlude Copy when approached directly from below, and must
        //    not cancel the 200ms hover grace on slip.
        {
          const label = READ_STEER;
          const user = page.locator(".cv-user").filter({ hasText: label }).first();
          await user.scrollIntoViewIfNeeded();
          const hiddenZ = await user.evaluate((el) => {
            const art = el.closest<HTMLElement>("article.acpmux-row")!;
            const ownGap = art.querySelector<HTMLElement>(":scope > .acpmux-row__gap");
            if (ownGap) {
              ownGap.style.height = "0px";
              ownGap.style.bottom = "0px";
            }
            const hidden = document.createElement("article");
            hidden.className = "acpmux-row acpmux-user";
            hidden.setAttribute("data-row-id", "carried-synthetic");
            hidden.setAttribute("data-empty-row", "true");
            hidden.style.top = `${art.offsetTop + art.offsetHeight}px`;
            const gap = document.createElement("span");
            gap.className = "acpmux-row__gap";
            gap.style.bottom = "-32px";
            gap.style.height = "32px";
            gap.style.boxSizing = "content-box";
            hidden.appendChild(gap);
            art.insertAdjacentElement("afterend", hidden);
            return getComputedStyle(hidden).zIndex;
          });
          if (hiddenZ !== "0") {
            failures.push(`${engineName} hidden empty acpmux-user row had resting z-index=${hiddenZ}, expected 0`);
          }
          const bBox = (await user.locator(".cv-user__bubble").first().boundingBox())!;
          const aBox = (await user.locator(".cv-user__actions").first().boundingBox())!;
          const cBox = (await user.locator(".cv-user__actions button[aria-label='Copy']").first().boundingBox())!;
          const copyX = cBox.x + cBox.width / 2;
          const copyY = cBox.y + cBox.height / 2;
          // Park on Worked-for below, then land straight on Copy without crossing the bubble.
          await page.mouse.move(copyX, aBox.y + aBox.height + 16);
          await advance(page, HIDE_BY_MS);
          await page.mouse.move(copyX, copyY);
          await settle(page);
          const hit = await probe(page, label, copyX, copyY);
          if (!hit.hovered || hit.opacity < 0.99 || !hit.underActions) {
            failures.push(
              `${engineName} hidden acpmux-user sibling occluded Copy at rest: hovered=${hit.hovered} opacity=${hit.opacity} underActions=${hit.underActions} hit=${hit.hit} stack=${JSON.stringify(hit.stack)}`,
            );
          }
          // Slip into the hidden acpmux-user row's .acpmux-row__gap and confirm 200ms hover grace holds.
          const slipX = Math.min(bBox.x, aBox.x) - 12;
          await page.mouse.move(slipX, copyY);
          await advance(page, GRACE_PROBE_MS);
          const duringGrace = await probe(page, label, slipX, copyY);
          if (duringGrace.opacity < 0.99) {
            failures.push(
              `${engineName} hidden acpmux-user sibling killed hover grace at ${GRACE_PROBE_MS}ms: opacity=${duringGrace.opacity} hit=${duringGrace.hit}`,
            );
          }
        }

        console.log(`INNER_MESSAGE_HOVER_COPY_${engineName}`, JSON.stringify({ failures }));
        expect(failures).toEqual([]);
      } finally {
        await pane.close();
        await browser.close();
      }
    }, 240_000);
  }
});
