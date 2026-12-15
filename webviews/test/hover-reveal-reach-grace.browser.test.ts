// cmux-web-test-timeout: 900
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Every control the transcript reveals on hover can be reached and clicked (Leo, 2026-12-15, on a
// message's hover row: "the hover click targets for this need to be done too... i hover near here
// and the hoverable area is only the box making the icons at the bottom show up... then my mouse
// goes over and it goes out of the picture"; "fix every single class of problem").
//
// The real pane on a stand-in acpmux daemon, a real mouse in Chromium and WebKit. For each surface
// that reveals a row of controls (a prompt's row, a reply's row, a turn's footer, a tool card's
// corner buttons), on every instance in the chat:
//
// - path: the pointer goes from the content, through the gap, onto each control in 3 px steps, as a
//   hand moves it. At every step past the content the row is wanted shown, and over a control the
//   control is what the pointer is on.
// - grace: the pointer slips just off the hover region (a hand overshooting), stays GRACE_PROBE_MS
//   on the page's virtual clock (timers by Playwright's clock, CSS transitions by seeking their
//   animations), and the row is still shown; it then reaches the control and the click lands there.
//   After HIDE_BY_MS away the row is gone again: the grace never sticks a row up.
// - focus: keyboard focus on a control keeps its row shown with the pointer elsewhere.
// - target: each control's hit box is at least MIN_TARGET_PX tall through its middle, and nothing
//   between neighbouring controls is a dead gap.
//
// It logs `HOVER_REVEAL_REACH {...}` per engine and surface, and asserts no failures.
// Rerun: cmux-ci test --setup playwright -- \
//   'cd webviews && CMUX_BROWSER_TESTS=1 bun test test/hover-reveal-reach-grace.browser.test.ts'
import { expect, test } from "bun:test";
import { chromium, webkit, type BrowserType, type ElementHandle, type Locator, type Page } from "playwright";
import { papercutPane, type PapercutStep } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("hover-reveal-reach-grace.browser.test.ts", async () => {
  /// How long the pointer stays off the region before it comes back: a hand's overshoot.
  const GRACE_PROBE_MS = 120; // motion-allow: a probe point inside the 200 ms grace, not a motion step
  /// By then a row the pointer left is hidden again.
  const HIDE_BY_MS = 700;
  /// The least height a control's hit box has through its middle.
  const MIN_TARGET_PX = 28;

  type Surface = {
    name: string;
    /// The element whose hover the stylesheet reveals the row on.
    owner: string;
    /// The revealed row, inside `owner`.
    row: string;
    /// The row's clickable controls.
    controls: string;
  };

  const SURFACES: Surface[] = [
    {
      name: "prompt row",
      owner: ".cv-user",
      row: ".cv-user__actions",
      controls: ".cv-iconbtn:not([aria-disabled='true'])",
    },
    { name: "reply row", owner: ".acpmux-assistant", row: ".cv-reply-actions", controls: "button:not([disabled])" },
    {
      name: "turn footer",
      owner: ".acpmux-turnSummary",
      row: ".cv-turn-actions:not(.cv-reply-actions)",
      controls: "button:not([disabled])",
    },
    { name: "shell card", owner: ".cv-shell", row: ".cv-shell__actions", controls: "button:not([disabled])" },
    { name: "code card", owner: ".cv-codeblock", row: ".cv-codeblock__actions", controls: "button:not([disabled])" },
  ];

  const FILE = "hover-reveal-reach-grace.browser.test.ts";
  const chunk = (text: string) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
  });
  const tool = (id: string, title: string, command: string, output: string) =>
    [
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
              rawInput: { command },
            },
          },
        },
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
              rawOutput: { stdout: output, exit_code: 0 },
              content: [{ type: "content", content: { type: "text", text: output } }],
            },
          },
        },
      ],
    ] as PapercutStep[];

  /// Two prompts, the second answered with a command and a reply that holds a code block.
  const extra: PapercutStep[] = [
    ["mux", "user_message", { text: "do u see all the stuff on the left", promptId: "p-a" }],
    ["mux", "turn_started", {}],
    ["in", "agent_message_chunk", chunk("Yes: the sidebar, the tab column and the terminal.")],
    ["mux", "turn_result", { status: "completed" }],
    ["mux", "user_message", { text: "list the files and show me the config", promptId: "p-b" }],
    ["mux", "turn_started", {}],
    ...tool(
      "t-ls",
      "ls -la",
      "ls -la",
      "total 8\ndrwxr-xr-x  4 me  staff  128 Dec 15 09:00 .\n-rw-r--r--  1 me  staff   42 Dec 15 09:00 cmux.json\n",
    ),
    [
      "in",
      "agent_message_chunk",
      chunk('Answer: the config is\n\n```json\n{\n  "theme": "dark",\n  "font": 13\n}\n```\n\nand nothing else.'),
    ],
    ["mux", "turn_result", { status: "completed" }],
  ];

  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][])
    if (await probeEngineOrSkip(FILE, engine[0], engine[1])) engines.push(engine);

  /// HOVER_REVEAL_DEMO=1 (with PAPERCUT_VIDEO_DIR): the before/after clip instead of the checks, in
  /// real time in Chromium, a dot drawn where the pointer is: for a prompt and a turn footer, the
  /// pointer comes down from the message, slips a little past the row's end, comes back to Copy
  /// GRACE_PROBE_MS later and clicks.
  const DEMO = process.env.HOVER_REVEAL_DEMO === "1";
  if (DEMO)
    test("demo: a slip past the row and back, in real time", async () => {
      const browser = await chromium.launch({ headless: true });
      const pane = await papercutPane(() => browser, {
        turns: 1,
        running: false,
        extra,
        ready: "text=and nothing else.",
      });
      try {
        const page = await pane.open({ width: 1100, height: 1000 }, async (page) => {
          await page.addInitScript(() => {
            addEventListener("DOMContentLoaded", () => {
              const dot = document.createElement("div");
              dot.style.cssText =
                "position:fixed;z-index:2147483647;width:14px;height:14px;margin:-7px 0 0 -7px;border-radius:50%;background:rgba(255,64,64,.85);pointer-events:none;left:-20px;top:-20px";
              document.body.append(dot);
              addEventListener(
                "mousemove",
                (e) =>
                  Object.assign(dot.style, {
                    left: `${(e as MouseEvent).clientX}px`,
                    top: `${(e as MouseEvent).clientY}px`,
                  }),
                true,
              );
              addEventListener("mousedown", () => (dot.style.transform = "scale(.6)"), true);
              addEventListener("mouseup", () => (dot.style.transform = ""), true);
            });
            document.addEventListener("click", (event) => event.preventDefault(), true);
          });
        });
        for (const surface of SURFACES.filter((s) => s.name === "prompt row" || s.name === "turn footer")) {
          const owner = page
            .locator(surface.owner)
            .filter({ has: page.locator(surface.row) })
            .first();
          await owner.scrollIntoViewIfNeeded();
          const row = owner.locator(surface.row).first();
          const copy = row.locator(surface.controls).filter({ visible: true }).first();
          const content = (await contentBox(page, owner, surface))!;
          await page.mouse.move(2, 2, { steps: 10 });
          // fixed-wait: the demo clip is recorded in real time; the pause is what the viewer sees
          await page.waitForTimeout(500);
          await page.mouse.move(content.x + content.width - 30, content.y + content.height / 2, { steps: 25 });
          // fixed-wait: the demo clip is recorded in real time; the pause is what the viewer sees
          await page.waitForTimeout(600);
          const rowBox = (await row.boundingBox())!;
          const ownerBox = (await owner.boundingBox())!;
          const slip = {
            x: Math.max(rowBox.x + rowBox.width, ownerBox.x + ownerBox.width) + 14,
            y: rowBox.y + rowBox.height / 2,
          };
          await page.mouse.move(slip.x, slip.y, { steps: 20 });
          // fixed-wait: the demo clip is recorded in real time; the pause is what the viewer sees
          await page.waitForTimeout(GRACE_PROBE_MS);
          const box = (await copy.boundingBox())!;
          await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2, { steps: 30 });
          // fixed-wait: the demo clip is recorded in real time; the pause is what the viewer sees
          await page.waitForTimeout(250);
          await page.mouse.down();
          await page.mouse.up();
          // fixed-wait: the demo clip is recorded in real time; the pause is what the viewer sees
          await page.waitForTimeout(900);
        }
      } finally {
        await pane.close();
        await browser.close();
      }
    }, 300_000);

  if (!DEMO)
    for (const [engineName, engine] of engines)
      test(`${engineName}: every hover-revealed control is reachable, kept through a short slip, and clickable`, async () => {
        const browser = await engine.launch({ headless: true });
        const pane = await papercutPane(() => browser, {
          turns: 1,
          running: false,
          extra,
          ready: "text=and nothing else.",
        });
        const report: Record<string, { instances: number; failures: string[] }> = {};
        try {
          const page = await pane.open({ width: 1100, height: 1000 }, async (page) => {
            await page.addInitScript(() => {
              const w = window as unknown as { __clicks: string[] };
              w.__clicks = [];
              document.addEventListener(
                "click",
                (event) => {
                  const el = event.target as Element | null;
                  const control = el?.closest("button, [role='button']");
                  w.__clicks.push(control?.getAttribute("data-hover-probe") ?? "");
                  // Keep the probe's clicks from doing what the controls do (copy, fork, menus).
                  event.preventDefault();
                  event.stopPropagation();
                },
                true,
              );
              Object.defineProperty(navigator, "clipboard", {
                value: { write: async () => {}, writeText: async () => {} },
                configurable: true,
              });
            });
          });
          // The virtual clock from here on: the chat is drawn, its timers now run only as `advance` says.
          await page.clock.install();

          for (const surface of SURFACES) {
            const failures: string[] = [];
            const owners = page.locator(surface.owner).filter({ has: page.locator(surface.row) });
            const instances = await owners.count();
            report[surface.name] = { instances, failures };
            for (let index = 0; index < instances; index++) {
              const owner = owners.nth(index);
              await owner.scrollIntoViewIfNeeded();
              const row = owner.locator(surface.row).first();
              const content = await contentBox(page, owner, surface);
              if (!content) {
                failures.push(`${surface.name} #${index}: no content box above its row`);
                continue;
              }
              // The row's controls as they are while it is shown under the pointer (some draw only then),
              // held as elements so every later step measures the same button.
              const rowBox = await row.boundingBox();
              if (!rowBox) continue;
              await page.mouse.move(rowBox.x + rowBox.width / 2, rowBox.y + rowBox.height / 2);
              await settle(page);
              const controls: ElementHandle<Node>[] = [];
              for (const handle of await row.locator(surface.controls).elementHandles()) {
                const box = await handle.boundingBox();
                if (box && box.width > 0 && box.height > 0) controls.push(handle);
              }
              const count = controls.length;
              if (count === 0) continue;
              const where = `${surface.name} #${index}`;
              // Every control named before any move, so a failure says which one the pointer is on instead.
              for (const [i, handle] of controls.entries())
                await handle.evaluate(
                  (el, id) => (el as Element).setAttribute("data-hover-probe", id),
                  `${where}/${i}`,
                );

              // Path: content -> gap -> each control.
              for (let at = 0; at < count; at++) {
                const control = controls[at]!;
                // From the content's right end to every control; from its left end (a wide bubble's is far
                // from the row) to the first.
                for (const from of [
                  { x: content.x + content.width - 12, y: content.y + content.height / 2 },
                  ...(at === 0 ? [{ x: content.x + 12, y: content.y + content.height / 2 }] : []),
                ]) {
                  await park(page);
                  await page.mouse.move(from.x, from.y);
                  const box = (await control.boundingBox())!;
                  const to = { x: box.x + box.width / 2, y: box.y + box.height / 2 };
                  const steps = Math.max(4, Math.ceil(Math.hypot(to.x - from.x, to.y - from.y) / 4));
                  for (let step = 1; step <= steps; step++) {
                    const x = from.x + ((to.x - from.x) * step) / steps;
                    const y = from.y + ((to.y - from.y) * step) / steps;
                    await page.mouse.move(x, y);
                    if (inside(content, x, y, -1)) continue;
                    await settle(page);
                    const seen = await probe(page, row, x, y);
                    // On the edge two touching buttons share, either may take it: judged 1 px inside the box.
                    const onControl = inside(box, x, y, -1);
                    if (!seen.shown || (onControl && !seen.under.includes(`${where}/${at}`))) {
                      const now = (await control.boundingBox())!;
                      failures.push(
                        `${where} control ${at}: path from (${from.x.toFixed(0)}, ${from.y.toFixed(0)}) at (${x.toFixed(1)}, ${y.toFixed(1)}): shown ${seen.shown}, under ${seen.under || "-"}; aimed at ${box.x.toFixed(0)}+${box.width.toFixed(0)}, now ${now.x.toFixed(0)}+${now.width.toFixed(0)}; ${seen.stack.join(" > ")}`,
                      );
                      break;
                    }
                  }
                }
              }

              // Grace: shown, a slip just off the region, back within the grace, the click lands.
              const first = controls[0]!;
              const firstId = `${where}/0`;
              await park(page);
              await page.mouse.move(content.x + content.width / 2, content.y + content.height / 2);
              await settle(page);
              const slip = await slipPoint(page, owner, surface);
              if (!slip) failures.push(`${where}: no point just off its hover region to slip to`);
              else {
                await page.mouse.move(slip.x, slip.y);
                await advance(page, GRACE_PROBE_MS);
                const kept = await probe(page, row, slip.x, slip.y);
                if (!kept.shown)
                  failures.push(
                    `${where}: hidden ${GRACE_PROBE_MS} ms after a slip to (${slip.x.toFixed(0)}, ${slip.y.toFixed(0)}); ${await row.evaluate(
                      (row) => {
                        const s = getComputedStyle(row);
                        return `transition ${s.transitionProperty} ${s.transitionDuration} ${s.transitionDelay}, opacity ${s.opacity}, transitions ${row.getAnimations().length}, under ${document.elementsFromPoint(0, 0).length}`;
                      },
                    )}; ${kept.stack.join(" > ")}`,
                  );
                const box = (await first.boundingBox())!;
                await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2, { steps: 4 });
                await settle(page);
                await page.evaluate(() => ((window as unknown as { __clicks: string[] }).__clicks = []));
                await page.mouse.down();
                await page.mouse.up();
                const clicks = await page.evaluate(() => (window as unknown as { __clicks: string[] }).__clicks);
                if (!clicks.includes(firstId))
                  failures.push(`${where}: the click after the slip landed on ${clicks.join(",") || "nothing"}`);
                // Away for good: hidden again.
                await page.mouse.move(slip.x, slip.y);
                await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
                await advance(page, HIDE_BY_MS);
                const gone = await probe(page, row, slip.x, slip.y);
                if (gone.shown && !(await alwaysShown(page, row)))
                  failures.push(`${where}: still shown ${HIDE_BY_MS} ms after the pointer left`);
              }

              // Focus: a key on a control keeps its row with the pointer away.
              await park(page);
              await first.evaluate((el) => (el as HTMLElement).focus({ focusVisible: true } as FocusOptions));
              await page.keyboard.press("Shift");
              await advance(page, HIDE_BY_MS);
              if (!(await probe(page, row, 2, 2)).shown)
                failures.push(`${where}: hidden while a control holds keyboard focus`);
              await first.evaluate((el) => (el as HTMLElement).blur());

              // Target: tall enough through each control's middle, no dead gap between neighbours.
              await page.mouse.move(content.x + content.width / 2, content.y + content.height / 2);
              await settle(page);
              for (let at = 0; at < count; at++) {
                const id = `${where}/${at}`;
                const box = (await controls[at]!.boundingBox())!;
                const tall = await reach(page, box.x + box.width / 2, box.y + box.height / 2, 0, 1, id);
                if (tall < MIN_TARGET_PX)
                  failures.push(`${id}: hit box ${tall} px tall through its middle, under ${MIN_TARGET_PX}`);
                if (at + 1 < count) {
                  const next = (await controls[at + 1]!.boundingBox())!;
                  if (next.y === box.y && next.x > box.x) {
                    const y = box.y + box.height / 2;
                    const gap = await page.evaluate(
                      ([from, to, y]) => {
                        for (let x = from; x < to; x++)
                          if (!document.elementFromPoint(x, y)?.closest("[data-hover-probe]")) return x;
                        return -1;
                      },
                      [Math.ceil(box.x + box.width / 2), next.x + next.width / 2, y] as const,
                    );
                    if (gap >= 0) failures.push(`${id}: dead gap at x ${gap} before the next control`);
                  }
                }
              }
            }
            console.log(
              "HOVER_REVEAL_REACH",
              JSON.stringify({ engine: engineName, surface: surface.name, ...report[surface.name] }),
            );
          }
          expect(report["prompt row"]!.instances).toBeGreaterThan(0);
          expect(report["turn footer"]!.instances + report["reply row"]!.instances).toBeGreaterThan(0);
          expect(
            Object.entries(report).flatMap(([name, { failures }]) => failures.map((f) => `${name}: ${f}`)),
          ).toEqual([]);
        } finally {
          await pane.close();
          await browser.close();
        }
      }, 420_000);

  type Box = { x: number; y: number; width: number; height: number };

  function inside(box: Box, x: number, y: number, slack: number): boolean {
    return (
      x >= box.x - slack && x <= box.x + box.width + slack && y >= box.y - slack && y <= box.y + box.height + slack
    );
  }

  async function park(page: Page) {
    await page.mouse.move(2, 2);
    await advance(page, HIDE_BY_MS);
  }

  /// The frame after a move (WebKit updates hover with the frame; the page's own rAF is on the virtual
  /// clock, so this waits in real time), every transition run to the end the stylesheet now wants.
  async function settle(page: Page) {
    // fixed-wait: one real rendered frame (WebKit updates hover with the frame); the page's rAF is on the virtual clock, so no page condition can stand in for it
    await page.waitForTimeout(34);
    await page.evaluate(() => {
      for (const animation of document.getAnimations()) {
        if (animation.playState === "finished" || !(animation instanceof CSSTransition)) continue;
        animation.finish();
      }
    });
  }

  /// `ms` on the page's virtual clock since the last move: its timers by Playwright's clock, CSS
  /// transitions by holding each at `ms` from its start, so a grace in either is read at exactly `ms`.
  async function advance(page: Page, ms: number) {
    // fixed-wait: one real rendered frame (WebKit updates hover with the frame); the page's rAF is on the virtual clock, so no page condition can stand in for it
    await page.waitForTimeout(34);
    await page.evaluate(() => {
      for (const animation of document.getAnimations()) if (animation instanceof CSSTransition) animation.pause();
    });
    await page.clock.runFor(ms);
    await page.evaluate((ms) => {
      for (const animation of document.getAnimations()) {
        if (!(animation instanceof CSSTransition)) continue;
        animation.currentTime = ms;
      }
    }, ms);
  }

  async function probe(page: Page, row: Locator, x: number, y: number) {
    return row.evaluate(
      (row, [x, y]) => {
        const hit = document.elementFromPoint(x, y);
        const style = getComputedStyle(row);
        return {
          shown: Number(style.opacity) > 0.99 && style.visibility !== "hidden" && style.display !== "none",
          under:
            hit && row.contains(hit)
              ? (hit.closest("[data-hover-probe]")?.getAttribute("data-hover-probe") ?? "row")
              : "",
          stack: document
            .elementsFromPoint(x, y)
            .slice(0, 6)
            .map((el) => {
              const r = el.getBoundingClientRect();
              return `${el.tagName.toLowerCase()}.${String(el.className).split(" ").slice(0, 3).join(".")}[${el.getAttribute("data-hover-probe") ?? ""}@${r.x.toFixed(0)}+${r.width.toFixed(0)}x${r.y.toFixed(0)}+${r.height.toFixed(0)}]`;
            }),
        };
      },
      [x, y] as const,
    );
  }

  /// A row shown at rest (the chat's last reply keeps its buttons, Lucas 2026-11-26): not a grace that stuck.
  async function alwaysShown(page: Page, row: Locator): Promise<boolean> {
    await park(page);
    await settle(page);
    return (await probe(page, row, 2, 2)).shown;
  }

  /// What the person reads above the row: the owner's largest part that is not the row, or, for an
  /// owner that is only its row (a turn's footer), the element above it.
  async function contentBox(page: Page, owner: Locator, surface: Surface): Promise<Box | null> {
    return owner.evaluate((owner, rowSelector) => {
      const row = owner.querySelector(rowSelector)!;
      const parts = [...owner.querySelectorAll<HTMLElement>("*")].filter(
        (el) =>
          !el.contains(row) &&
          !row.contains(el) &&
          el.getBoundingClientRect().bottom <= row.getBoundingClientRect().top + 1,
      );
      let best: DOMRect | null = null;
      for (const el of parts) {
        const r = el.getBoundingClientRect();
        if (r.width < 8 || r.height < 8) continue;
        if (!best || r.width * r.height > best.width * best.height) best = r;
      }
      if (!best) {
        const above = owner.previousElementSibling?.getBoundingClientRect();
        if (above && above.height >= 8) best = above;
      }
      return best ? { x: best.x, y: best.y, width: best.width, height: best.height } : null;
    }, surface.row);
  }

  /// A point just off the owner's hover region and off every other owner of the same kind: a few px
  /// below the row, left of it, or right of the owner, whichever lands first in the viewport.
  async function slipPoint(page: Page, owner: Locator, surface: Surface): Promise<{ x: number; y: number } | null> {
    return owner.evaluate(
      (owner, [ownerSelector, rowSelector]) => {
        const row = owner.querySelector(rowSelector)!.getBoundingClientRect();
        const box = owner.getBoundingClientRect();
        const free = (x: number, y: number) => {
          if (x < 0 || y < 0 || x >= innerWidth || y >= innerHeight) return false;
          const hit = document.elementFromPoint(x, y);
          if (!hit || hit.closest(ownerSelector)) return false;
          // Into another transcript row is a move to that row (one action row at a time), not a slip.
          const other = hit.closest(".acpmux-row");
          return !other || other === owner.closest(".acpmux-row");
        };
        const tries: [number, number][] = [];
        for (let k = 4; k <= 24; k += 4) {
          tries.push([Math.max(row.right, box.right) + k, row.y + row.height / 2]);
          tries.push([Math.min(row.x, box.x) - k, row.y + row.height / 2]);
          tries.push([row.x + row.width / 2, Math.max(row.bottom, box.bottom) + k]);
        }
        for (const [x, y] of tries) if (free(x, y)) return { x, y };
        return null;
      },
      [surface.owner, surface.row] as const,
    );
  }

  /// How far the control `id` reaches through (x, y) along (dx, dy), both ways, in px.
  async function reach(page: Page, x: number, y: number, dx: number, dy: number, id: string): Promise<number> {
    return page.evaluate(
      ([x, y, dx, dy, id]) => {
        const hits = (k: number) =>
          document
            .elementFromPoint(x + dx * k, y + dy * k)
            ?.closest("[data-hover-probe]")
            ?.getAttribute("data-hover-probe") === id;
        let lo = 0;
        while (lo < 40 && hits(-(lo + 1))) lo++;
        let hi = 0;
        while (hi < 40 && hits(hi + 1)) hi++;
        return lo + hi + 1;
      },
      [x, y, dx, dy, id] as const,
    );
  }
});
