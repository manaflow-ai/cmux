// cmux-web-test-timeout: 900
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The chat's layout-shift budget, flow by flow (Leo, 2026-11-25: "layout shifts and awkward looking
// animations"). Six flows a person runs every day each get a budget the transcript and the composer
// must stay inside, judged on every painted frame:
//   send        type a prompt, Return, the reply streams in and the turn ends;
//   thinking    a turn that thinks first (a live thinking row), then answers;
//   compaction  /compact: a compaction row runs, finishes and its summary lands;
//   compaction-steer  /compact, and a prompt sent while it runs: the compaction folds, then the next
//               turn's Working for and Thinking take its place (Leo, 2026-11-25: "the worked for
//               collapsing the compaction and then the next worked for + thinking is weird");
//   background  a turn starts a background shell, answers and ends; the shell's end lands on the
//               idle chat afterwards;
//   typing      a reply streams while the person types the next prompt: the draft wraps past
//               several lines, takes Shift-Return lines, then is cleared, and the composer grows and
//               shrinks from a bottom that stays put (Leo, 2026-11-28: "especially the
//               typing-related speed ones, and especially the correctness of the
//               layout shifts");
//   reload      the page reloads onto the same chat: from its first frame nothing drawn moves, and
//               the composer and the newest row come back where they were;
//   timestamp   prompts sent two hours, then a day, after the last answer: the centered timestamp
//               line arrives above each (Leo, 2026-12-12: "centered timestamps that we nede to catch");
//   status      a turn runs tool calls whose status rows start, finish and fold as the turn ends;
//   shrink      a draft of several lines at rest, deleted line by line, then cleared: the composer
//               shrinks and the rows above come down as one;
//   attachment  an image pasted into the composer (its chip grows the dock), removed, pasted again
//               and sent with the prompt;
//   since       the person comes back to a chat that answered while they were away: the New line
//               draws on the return and dissipates (Leo, 2026-12-12: "esp with the "new" line break
//               thing").
// FLOW_BUSY=N keeps each page's main thread busy in N ms slices back to back, as a loaded host does
// (Leo, 2026-12-12: "the transcript keeps bouncing... esp at high load").
// The check is the gallery's box tracker (src/gallery/shift.ts) judged by followJudge.ts, the same one
// agent-chat-stream-no-shift-browser.test.ts reads for a streamed turn with tool calls: a stray move is
// a transcript row or the composer moving other than by the rows' shared follow or by a row above it
// growing. Each flow's worst stray (px), the composer's move across each step (px) and, in Chromium, the
// browser's own layout-shift score (the CLS sum of entries without recent input) must stay in BUDGET.
//
// The control: each flow runs once more with a seeded 24 px jump (a rested row and the composer
// translated mid-step, or on a reload's tenth frame), and the same verdict must name it. A budget
// check that cannot catch a planted shift would pass a real one.
//
//   CMUX_BROWSER_TESTS=1 bun test test/chat-flow-shift-budget-browser.test.ts
// FLOW_SHIFT_OUT=DIR (or $FAST_CHECKS_OUT) writes flow-shift.json with every step's numbers.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import type { BoxShift } from "../src/gallery/shift";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { installBoxTracker, installBoxTrackerOnLoad } from "./support/boxTrackerPage";
import { loadThroughNetworkChange, papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";
import {
  BUDGET,
  COMPOSER,
  FLOWS,
  KNOWN,
  SEED_PX,
  overBudget,
  type FlowName,
  type StepReport,
} from "./support/chatFlowShiftBudget";

await requireBrowserLane("chat-flow-shift-budget-browser.test.ts", async () => {
  setDefaultTimeout(600_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`chat-flow-shift-budget: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("chat flow shift budget", () => test("no engine", () => {}));
    return;
  }

  const OUT = process.env.FLOW_SHIFT_OUT ?? process.env.FAST_CHECKS_OUT;
  const BUSY = Number(process.env.FLOW_BUSY) || 0;
  /// The page's main thread busy in `ms` slices back to back, yielding between them (a loaded host).
  const busyLoop = (ms: number) => {
    const channel = new MessageChannel();
    channel.port1.onmessage = () => {
      const end = performance.now() + ms;
      while (performance.now() < end);
      channel.port2.postMessage(0);
    };
    channel.port2.postMessage(0);
  };
  /// The record the person had read through before they left (the since flow sets it for its return).
  const seen: { seq?: number } = {};
  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });
  const chunk = (text: string) =>
    update({
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text },
    });
  const thought = (text: string) =>
    update({
      sessionUpdate: "agent_thought_chunk",
      content: { type: "text", text },
    });
  const words = (text: string) => text.split(/(?<= )/);

  type Pane = Awaited<ReturnType<typeof papercutPane>>;
  type Play = (pane: Pane, page: Page) => Promise<void>;
  // fixed-wait: the stream's own cadence (deltas some tens of ms apart, as an agent sends them) is the input under test.
  const pause = (ms: number) => Bun.sleep(ms);
  const stream =
    (make: (text: string) => Record<string, unknown>, kind: string, texts: string[], gap = 35): Play =>
    async (pane) => {
      for (const text of texts) {
        pane.record(kind, make(text), "in");
        await pause(gap);
      }
    };
  /// Typed in the composer and sent with Return, as a person does; the stand-in acpmux echoes the
  /// prompt under the id the page sent it with.
  const send =
    (text: string, turn: string): Play =>
    async (pane, page) => {
      await page.locator(COMPOSER_EDITOR).first().click();
      await page.keyboard.type(text);
      const before = pane.prompts.length;
      const asked = pane.sent("session/prompt", pane.methods.filter((method) => method === "session/prompt").length);
      await page.keyboard.press("Enter");
      await asked;
      const promptId = pane.prompts[before]?._meta?.acpmux?.promptId as string;
      pane.record("user_message", { text, promptId, turnId: `t-${turn}` });
      pane.record("turn_started", {});
    };
  const ends: Play = async (pane) => pane.record("turn_result", { status: "completed" });
  /// A draft typed into the composer at a fast typist's pace while `during` plays (the reply streaming).
  const typeWhile =
    (keys: (page: Page) => Promise<void>, during: Play): Play =>
    async (pane, page) => {
      await page.locator(COMPOSER_EDITOR).first().click();
      const height = () =>
        page.evaluate((selector) => document.querySelector(selector)?.getBoundingClientRect().height ?? 0, COMPOSER);
      const before = await height();
      await Promise.all([keys(page), during(pane, page)]);
      // The draft grew the composer by at least a line: a flow whose keys never reach the field would
      // pass with 0px.
      expect(await height()).toBeGreaterThan(before + 12);
    };
  const DRAFT =
    "Next, cap the upload queue's retries at five and back off from half a second, doubling each try, " +
    "and keep the fetch client and the socket reconnect as they are since they already back off well. ";

  /// Text each flow must leave in the transcript.
  const DRAWN: Record<Exclude<FlowName, "reload" | "since">, string> = {
    send: "Only the queue needs the cap.",
    thinking: "asks the link for the current one",
    compaction: "/compact",
    "compaction-steer": "The cap now lives in one place.",
    background: "The dev server is up on port 5173.",
    typing: "The queue now backs off like the others.",
    timestamp: "The retry cap is still five.",
    status: "Both suites pass.",
    shrink: "Answer 10:",
    attachment: "The screenshot shows the stalled upload.",
  };
  /// Text a step must show once it settles: the live row the flow is about, before its turn folds it away.
  const SHOWS: Record<string, RegExp> = {
    thinking: /Thinking/,
    "compaction runs": /Compacting/,
    "next thinking": /Thinking/,
  };
  /// A background shell: the tool call that starts it, its result, and acpmux's task row going running.
  const BG = {
    taskId: "bg-call-flow",
    toolCallId: "call-flow-bg",
    command: "bun run dev",
    description: "bun run dev",
    origin: "bash",
  };
  const HOUR = 3600_000;
  /// A tool call's status row: starts running, then finishes with its output.
  const tool =
    (id: string, command: string, gap = 250): Play =>
    async (pane) => {
      pane.record(
        "tool_call",
        update({
          sessionUpdate: "tool_call",
          toolCallId: id,
          title: command,
          kind: "execute",
          status: "in_progress",
          rawInput: { command },
        }),
        "in",
      );
      await pause(gap);
      pane.record(
        "tool_call_update",
        update({
          sessionUpdate: "tool_call_update",
          toolCallId: id,
          status: "completed",
          content: [{ type: "content", content: { type: "text", text: `${command}\n12 pass\n0 fail` } }],
        }),
        "in",
      );
    };
  /// Pastes a PNG into the prompt, as a person pastes a screenshot (agent-pane-send-attachment-shift.test.ts).
  /// A screenshot pasted as a person pastes it: the paste comes from their key press (Cmd+V), so the
  /// page reads it as their input, as the typing flows' keys are. The image rides the key's own task.
  const pasteImage = async (page: Page) => {
    await page.evaluate(async (editor) => {
      const canvas = document.createElement("canvas");
      canvas.width = 640;
      canvas.height = 400;
      const context = canvas.getContext("2d")!;
      context.fillStyle = "#3a7bd5";
      context.fillRect(0, 0, 640, 400);
      const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
      const file = new File([blob], "Screenshot.png", { type: "image/png" });
      const onKey = (event: KeyboardEvent) => {
        if (event.key.toLowerCase() !== "v" || !(event.ctrlKey || event.metaKey)) return;
        document.removeEventListener("keydown", onKey, true);
        event.preventDefault();
        const data = new DataTransfer();
        data.items.add(file);
        document
          .querySelector(editor)!
          .dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
      };
      document.addEventListener("keydown", onKey, true);
    }, COMPOSER_EDITOR);
    await page.keyboard.press("ControlOrMeta+V");
  };
  const flows = (turn: string): Record<Exclude<FlowName, "reload" | "since">, [string, Play][]> => ({
    timestamp: [
      [
        "send two hours on",
        async (pane, page) => {
          pane.clock.offset += 2 * HOUR;
          await send(`Is the retry cap still five? (${turn})`, turn)(pane, page);
        },
      ],
      ["reply", stream(chunk, "agent_message_chunk", words("The retry cap is still five."))],
      ["turn ends", ends],
      [
        "send a day on",
        async (pane, page) => {
          pane.clock.offset += 26 * HOUR;
          await send(`And the backoff? (${turn})`, `${turn}-day`)(pane, page);
        },
      ],
      ["day reply", stream(chunk, "agent_message_chunk", words("It still doubles from half a second."))],
      ["day turn ends", ends],
    ],
    status: [
      ["send", send(`Run both suites. (${turn})`, turn)],
      ["first tool", tool(`st-a-${turn}`, "bun test upload")],
      ["second tool", tool(`st-b-${turn}`, "bun test socket", 600)],
      ["reply", stream(chunk, "agent_message_chunk", words("Both suites pass."))],
      ["turn ends", ends],
    ],
    shrink: [
      [
        "draft of lines",
        async (_pane, page) => {
          await page.locator(COMPOSER_EDITOR).first().click();
          const field = page.locator(".acpmux-main > .acpmux-dock .acpmux-md-field").first();
          const before = (await field.boundingBox())?.height ?? 0;
          await page.keyboard.type("Cap the upload retries:", { delay: 10 });
          for (const line of ["- five tries", "- half a second first", "- doubling each", "- then give up"]) {
            await page.keyboard.press("Shift+Enter");
            await page.keyboard.type(line, { delay: 10 });
          }
          // The draft grew the composer (else its shrink, the case under test, never plays): five lines
          // are well over two of one.
          await settle(page);
          expect((await field.boundingBox())?.height ?? 0).toBeGreaterThan(before * 2);
        },
      ],
      [
        "delete line by line",
        async (_pane, page) => {
          for (let line = 0; line < 4; line++) {
            await page.keyboard.press("Shift+Home");
            await page.keyboard.press("Backspace");
            await page.keyboard.press("Backspace");
            await pause(120);
          }
        },
      ],
      [
        "clear",
        async (_pane, page) => {
          await page.keyboard.press("ControlOrMeta+a");
          await page.keyboard.press("Backspace");
        },
      ],
    ],
    attachment: [
      [
        "paste image",
        async (_pane, page) => {
          await page.locator(COMPOSER_EDITOR).first().click();
          await page.keyboard.type("Why does this stall? ");
          await pasteImage(page);
          await page.locator(`${COMPOSER} .acpmux-attachment`).first().waitFor();
        },
      ],
      [
        "remove image",
        async (_pane, page) => {
          const chip = page.locator(`${COMPOSER} .acpmux-attachment`).last();
          await chip.hover();
          const remove = page.locator(`${COMPOSER} .acpmux-attachment-remove`).last();
          if (await remove.count()) await remove.click({ force: true });
          else await page.keyboard.press("Backspace");
          await page.locator(`${COMPOSER} .acpmux-attachment`).waitFor({ state: "detached" });
        },
      ],
      [
        "paste again",
        async (_pane, page) => {
          await page.locator(COMPOSER_EDITOR).first().click();
          await pasteImage(page);
          await page.locator(`${COMPOSER} .acpmux-attachment`).first().waitFor();
        },
      ],
      [
        "send with image",
        async (pane, page) => {
          const before = pane.prompts.length;
          const asked = pane.sent(
            "session/prompt",
            pane.methods.filter((method) => method === "session/prompt").length,
          );
          await page.keyboard.press("Enter");
          await asked;
          const promptId = pane.prompts[before]?._meta?.acpmux?.promptId as string;
          pane.record("user_message", { text: "Why does this stall? ", promptId, turnId: `t-${turn}` });
          pane.record("turn_started", {});
        },
      ],
      ["reply", stream(chunk, "agent_message_chunk", words("The screenshot shows the stalled upload."))],
      ["turn ends", ends],
    ],

    send: [
      ["send", send(`Which retry loops sleep a fixed time? (${turn})`, turn)],
      [
        "reply",
        stream(
          chunk,
          "agent_message_chunk",
          words(
            "The upload queue sleeps a fixed second between tries; the fetch client and the socket reconnect " +
              "back off.\n\n- fetch client\n- socket reconnect\n- upload queue\n\nOnly the queue needs the cap.",
          ),
        ),
      ],
      ["turn ends", ends],
    ],
    thinking: [
      ["send", send(`Why does the upload stall after a reconnect? (${turn})`, turn)],
      [
        "thinking",
        stream(
          thought,
          "agent_thought_chunk",
          words(
            "The stall starts after a reconnect, so the queue must hold a socket that closed. " +
              "Its retry reads the old handle and waits for a close that already happened. ",
          ),
        ),
      ],
      [
        "answer",
        stream(
          chunk,
          "agent_message_chunk",
          words("The queue keeps the closed socket. It now asks the link for the current one on every retry."),
        ),
      ],
      ["turn ends", ends],
    ],
    compaction: [
      ["send", send("/compact", turn)],
      [
        "compaction runs",
        async (pane) =>
          pane.record(
            "compaction",
            update({
              sessionUpdate: "compaction",
              state: "running",
              reason: "manual",
            }),
            "in",
          ),
      ],
      [
        "compaction ends",
        async (pane) =>
          pane.record(
            "compaction",
            update({
              sessionUpdate: "compaction",
              state: "completed",
              reason: "manual",
              tokensBefore: 182000,
            }),
            "in",
          ),
      ],
      [
        "summary",
        async (pane) =>
          pane.record(
            "compaction_summary",
            update({
              sessionUpdate: "compaction_summary",
              text: `Summary (${turn}): retry caps, upload queue.`,
            }),
            "in",
          ),
      ],
      ["turn ends", ends],
    ],
    "compaction-steer": [
      ["send", send("/compact", turn)],
      [
        "compaction runs",
        async (pane) =>
          pane.record(
            "compaction",
            update({
              sessionUpdate: "compaction",
              state: "running",
              reason: "manual",
            }),
            "in",
          ),
      ],
      // Typed and sent while the compaction runs: it waits for the compaction's turn to end.
      ["steer during compaction", send(`Now move the retry cap into one place. (${turn})`, `${turn}-next`)],
      [
        "compaction ends",
        async (pane) => {
          pane.record(
            "compaction",
            update({
              sessionUpdate: "compaction",
              state: "completed",
              reason: "manual",
              tokensBefore: 182000,
            }),
            "in",
          );
          pane.record(
            "compaction_summary",
            update({
              sessionUpdate: "compaction_summary",
              text: `Summary (${turn}): retry caps, upload queue.`,
            }),
            "in",
          );
          pane.record("turn_result", { status: "completed" });
        },
      ],
      [
        "next thinking",
        async (pane, page) => {
          pane.record("turn_started", {});
          await stream(
            thought,
            "agent_thought_chunk",
            words("The cap is read in three places; one constant will do. "),
          )(pane, page);
        },
      ],
      [
        "next answer",
        stream(chunk, "agent_message_chunk", words("The cap now lives in one place. The three callers read it.")),
      ],
      ["turn ends", ends],
    ],
    background: [
      ["send", send(`Run the dev server and tell me when it is up. (${turn})`, turn)],
      [
        "background starts",
        async (pane) => {
          const call = {
            toolCallId: BG.toolCallId,
            title: BG.command,
            kind: "execute",
          };
          pane.record(
            "tool_call",
            update({
              sessionUpdate: "tool_call",
              ...call,
              status: "in_progress",
              rawInput: {
                command: BG.command,
                description: BG.command,
                run_in_background: true,
              },
            }),
            "in",
          );
          await pause(200);
          pane.record(
            "tool_call_update",
            update({
              sessionUpdate: "tool_call_update",
              toolCallId: BG.toolCallId,
              status: "completed",
              content: [
                {
                  type: "content",
                  content: {
                    type: "text",
                    text: "Command running in background with ID: bg-1",
                  },
                },
              ],
            }),
            "in",
          );
          await pause(100);
          pane.record(
            "background_task_update",
            update({
              sessionUpdate: "background_task_update",
              ...BG,
              state: "running",
            }),
            "in",
          );
        },
      ],
      ["reply", stream(chunk, "agent_message_chunk", words("The dev server is up on port 5173."))],
      ["turn ends", ends],
      [
        "background ends",
        async (pane) =>
          pane.record(
            "background_task_update",
            update({
              sessionUpdate: "background_task_update",
              ...BG,
              state: "completed",
            }),
            "in",
          ),
      ],
    ],
    typing: [
      ["send", send(`Which retry loops sleep a fixed time? (${turn})`, turn)],
      [
        "type while streaming",
        typeWhile(
          (page) => page.keyboard.type(DRAFT + DRAFT, { delay: 25 }),
          stream(
            chunk,
            "agent_message_chunk",
            words(
              "The upload queue sleeps a fixed second between tries. The fetch client and the socket reconnect " +
                "already back off, so only the queue needs a cap and a doubling wait.\n\n- fetch client\n" +
                "- socket reconnect\n- upload queue\n\nThe queue now backs off like the others.",
            ),
            60,
          ),
        ),
      ],
      [
        "new lines while streaming",
        typeWhile(
          async (page) => {
            for (const line of ["- fetch client", "- socket reconnect", "- upload queue"]) {
              await page.keyboard.press("Shift+Enter");
              await page.keyboard.type(line, { delay: 25 });
            }
          },
          stream(chunk, "agent_message_chunk", words(" More on the cap follows once the change lands."), 60),
        ),
      ],
      [
        "clear draft",
        async (_pane, page) => {
          await page.keyboard.press("ControlOrMeta+a");
          await page.keyboard.press("Backspace");
        },
      ],
      ["turn ends", ends],
    ],
  });

  /// Every finite animation over, then the transcript's offset and height the same over 12 painted frames.
  const settle = (page: Page) =>
    page.evaluate(async () => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const moving = () =>
        document
          .getAnimations()
          .some(
            (animation) =>
              animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
          );
      let last = "";
      for (let held = 0, frames = 0; held < 12 && frames < 600; frames += 1) {
        await window.cmuxPaintFrame();
        const now = `${scroller.scrollTop}:${scroller.scrollHeight}`;
        held = now === last && !moving() ? held + 1 : 0;
        last = now;
      }
    });
  const composerBottom = (page: Page) =>
    page.evaluate(
      (selector) => document.querySelector<HTMLElement>(selector)?.getBoundingClientRect().bottom ?? Number.NaN,
      COMPOSER,
    );
  /// The newest row's top in the viewport, for the reload's return check.
  const newestRowTop = (page: Page) =>
    page.evaluate((rowSelector) => {
      const rows = [...document.querySelectorAll<HTMLElement>(rowSelector)].filter(
        (row) => row.getBoundingClientRect().height > 0,
      );
      return rows.at(-1)?.getBoundingClientRect().top ?? Number.NaN;
    }, TRANSCRIPT_ROW);

  /// Layout-shift entries from each document's start (Chromium; WebKit has none), read and cleared per step.
  const installClsRecorder = (page: Page) =>
    page.addInitScript(() => {
      const w = window as unknown as {
        cmuxFlowCls: number;
        cmuxFlowClsBy: { value: number; line: string }[];
        cmuxFlowClsLive: boolean;
      };
      w.cmuxFlowCls = 0;
      w.cmuxFlowClsBy = [];
      w.cmuxFlowClsLive = false;
      try {
        new PerformanceObserver((list) => {
          for (const entry of list.getEntries() as unknown as {
            value: number;
            hadRecentInput: boolean;
            sources?: { node?: Node | null; previousRect: DOMRectReadOnly; currentRect: DOMRectReadOnly }[];
          }[]) {
            if (entry.hadRecentInput) continue;
            w.cmuxFlowCls += entry.value;
            // What moved: each source's box, from where to where (a row by its id).
            for (const source of entry.sources ?? []) {
              const node = source.node instanceof Element ? source.node : source.node?.parentElement;
              const id = node?.closest("[data-row-id]")?.getAttribute("data-row-id");
              const name = node
                ? `${node.tagName.toLowerCase()}.${[...node.classList].slice(0, 2).join(".")}${id ? `[${id}]` : ""}`
                : "?";
              const { previousRect: from, currentRect: to } = source;
              w.cmuxFlowClsBy.push({
                value: entry.value,
                line: `${name} y${Math.round(from.y)}->${Math.round(to.y)} h${Math.round(from.height)}->${Math.round(to.height)} (${entry.value.toFixed(4)})`,
              });
            }
          }
        }).observe({ type: "layout-shift", buffered: true });
        w.cmuxFlowClsLive = true;
      } catch {
        // WebKit: no layout-shift entries.
      }
      // The live line's gap under the nearest drawn row above it, each painted frame (both engines):
      // `Thinking` must travel up with `Working for` / the sent prompt and stay connected under the
      // reply rather than sitting stranded at the foot of the send room.
      const live = window as unknown as { cmuxLiveGaps: number[] };
      live.cmuxLiveGaps = [];
      window.cmuxAfterPaint(() => {
        const row = document.querySelector<HTMLElement>('.acpmux-row[data-row-id="thinking-live"]');
        const box = row?.getBoundingClientRect();
        if (!row || !box || box.height <= 0) return;
        let aboveBottom = -Infinity;
        for (const candidate of document.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")) {
          if (candidate === row) continue;
          const rect = candidate.getBoundingClientRect();
          if (rect.height <= 0 || rect.bottom > box.top + 0.5) continue;
          if (rect.bottom > aboveBottom) aboveBottom = rect.bottom;
        }
        if (Number.isFinite(aboveBottom)) live.cmuxLiveGaps.push(Math.round((box.top - aboveBottom) * 10) / 10);
      });
    });
  /** The layout-shift sources since the last read, largest first (empty in WebKit). */
  const takeClsBy = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { cmuxFlowClsBy?: { value: number; line: string }[] };
      const by = (w.cmuxFlowClsBy ?? [])
        .sort((a, b) => b.value - a.value)
        .slice(0, 4)
        .map(({ line }) => line);
      w.cmuxFlowClsBy = [];
      return by;
    });
  /** Largest gap (px) between `thinking-live` and the nearest drawn row above it since the last read. */
  const takeMaxLiveGap = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { cmuxLiveGaps?: number[] };
      const gaps = w.cmuxLiveGaps ?? [];
      w.cmuxLiveGaps = [];
      return gaps.length > 0 ? Math.max(...gaps) : 0;
    });
  const takeCls = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as {
        cmuxFlowCls: number;
        cmuxFlowClsLive: boolean;
      };
      const value = w.cmuxFlowClsLive ? Math.round(w.cmuxFlowCls * 10000) / 10000 : null;
      w.cmuxFlowCls = 0;
      return value;
    });

  /// The planted shift: once a row is drawn and `frames` more frames painted, a rested row in view and
  /// the composer move SEED_PX, with nothing else moving (a stray the judge must name).
  /// With `once`, it runs as an init script: only on the document a reload made after arming it.
  const SEED = (args: { px: number; frames: number; rowSelector: string; composer: string; once?: boolean }) => {
    if (args.once) {
      if (sessionStorage.getItem("cmuxSeedShift") !== "1") return;
      sessionStorage.removeItem("cmuxSeedShift");
    }
    const plant = async () => {
      const paint = () => new Promise<void>((done) => requestAnimationFrame(() => done()));
      while (!document.querySelector(args.rowSelector)) await paint();
      for (let frame = 0; frame < args.frames; frame += 1) await paint();
      const view = document.querySelector<HTMLElement>(".acpmux-scroll")?.getBoundingClientRect();
      const rows = [...document.querySelectorAll<HTMLElement>(args.rowSelector)].filter((row) => {
        const box = row.getBoundingClientRect();
        return box.height > 0 && (!view || (box.top >= view.top && box.bottom <= view.bottom));
      });
      const row = rows.at(-2) ?? rows.at(-1);
      if (row) row.style.translate = `0 ${args.px}px`;
      const composer = document.querySelector<HTMLElement>(args.composer);
      if (composer) composer.style.translate = `0 ${-args.px}px`;
    };
    void plant();
  };
  const seedArgs = {
    px: SEED_PX,
    frames: 4,
    rowSelector: TRANSCRIPT_ROW,
    composer: COMPOSER,
  };

  const reports: Record<string, StepReport[]> = {};
  const browsers = new Map<string, Browser>();
  let pane: Pane | undefined;
  let current: Browser | undefined;
  let serial = 0;
  beforeAll(async () => {
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
    const first = browsers.values().next().value!;
    // Ready on the newest row, not the seeded Answer 10: every flow before this one sent its turns to the
    // same chat, and past the transcript's mounted history (four windows) Answer 10 is not in the DOM at all,
    // so a later flow's page waited out its 120 s for it (base web-browser, webkit typing and reload, once the
    // typing flow's long replies landed).
    pane = await papercutPane(() => current ?? first, {
      turns: 10,
      running: false,
      ready: TRANSCRIPT_ROW,
      readyNewest: true,
      seen,
    });
  });
  afterAll(async () => {
    await pane?.close();
    for (const browser of browsers.values()) await browser.close();
    if (OUT) {
      fs.mkdirSync(OUT, { recursive: true });
      fs.writeFileSync(path.join(OUT, "flow-shift.json"), JSON.stringify(reports, null, 2));
    }
  });

  /// FLOW_TRACE=STEP logs every painted frame of steps named STEP: the rows' top, the scroll, the
  /// composer field's height and the rows' running animations, to find what moved.
  const TRACE = process.env.FLOW_TRACE;
  const trace = (page: Page, on: boolean) =>
    page.evaluate((on) => {
      const w = window as unknown as { cmuxTrace?: string[]; cmuxTraceOn?: boolean };
      if (!on) {
        w.cmuxTraceOn = false;
        return w.cmuxTrace ?? [];
      }
      w.cmuxTrace = [];
      w.cmuxTraceOn = true;
      let last = "";
      const tick = () => {
        if (!w.cmuxTraceOn) return;
        const view = document.querySelector<HTMLElement>(".acpmux-scroll");
        const thread = view?.querySelector<HTMLElement>(".acpmux-thread");
        const field = document.querySelector<HTMLElement>(".acpmux-main > .acpmux-dock .acpmux-md-field");
        const rows = [...(view?.querySelectorAll<HTMLElement>(".acpmux-row") ?? [])].filter(
          (r) => r.getBoundingClientRect().height > 0,
        );
        const anims = (thread?.getAnimations() ?? [])
          .map(
            (a) =>
              `${(a.effect as KeyframeEffect | null)
                ?.getKeyframes()
                .map((k) => k.translate)
                .join(">")}@${Math.round(Number(a.currentTime ?? -1))}${a.playState[0]}`,
          )
          .join(",");
        const line = `top ${Math.round((rows.at(-1)?.getBoundingClientRect().bottom ?? 0) * 10) / 10} st ${Math.round(view?.scrollTop ?? 0)} sh ${view?.scrollHeight} f ${Math.round((field?.getBoundingClientRect().height ?? 0) * 10) / 10} tr ${getComputedStyle(thread ?? document.body).translate} a[${anims}] r[${rows
          .slice(-4)
          .map((r) => {
            const b = r.getBoundingClientRect();
            return `${r.dataset.rowId}:${Math.round(b.top)}+${Math.round(b.height)}`;
          })
          .join(" ")}]`;
        if (line !== last) w.cmuxTrace!.push(`${Math.round(performance.now())} ${line}`);
        last = line;
        requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
      return [];
    }, on);
  const measure = async (page: Page, step: string, play: () => Promise<void>, seeded: boolean) => {
    const tracing = !!TRACE && !seeded && step === TRACE;
    if (tracing) await trace(page, true);
    const composerBefore = await composerBottom(page);
    await takeCls(page);
    await takeClsBy(page);
    await page.evaluate(() => window.cmuxBoxTracker!.start());
    if (seeded) await page.evaluate(SEED, seedArgs);
    await play();
    await settle(page);
    const shift: BoxShift = await page.evaluate(() => window.cmuxBoxTracker!.stop());
    if (tracing) for (const line of await trace(page, false)) console.log(`trace ${step} ${line}`);
    const follow = shift.follow!;
    return {
      step,
      stray: follow.worst,
      strays: follow.stray.slice(0, 4).map(({ label, dy, dx, follow, frame }) => ({
        label,
        dy,
        dx,
        follow,
        frame,
      })),
      composer: Math.round(Math.abs((await composerBottom(page)) - composerBefore) * 10) / 10,
      clsBy: await takeClsBy(page),
      cls: await takeCls(page),
    } satisfies StepReport;
  };

  /** Plays `flow` on a new page; with `seeded`, the planted jump lands in its second step (a reload's tenth frame). */
  const runFlow = async (engine: string, flow: FlowName, seeded: boolean): Promise<StepReport[]> => {
    current = browsers.get(engine)!;
    const turn = `${engine}-${flow}-${++serial}`;
    // What the page said, printed when the flow fails: a page that never draws a row waits out 120 s.
    const said: string[] = [];
    let opening: Page | undefined;
    const tell = async (why: unknown) => {
      const dom = await opening
        ?.evaluate(() => ({
          rows: document.querySelectorAll("article.acpmux-row").length,
          scroll: document.querySelector(".acpmux-scroll") !== null,
          text: document.body.innerText.slice(0, 300),
        }))
        .catch((error: unknown) => String(error));
      console.log(
        `flow-shift ${engine} ${flow} failed: ${String(why).slice(0, 300)}\n  dom ${JSON.stringify(dom)}\n  ${said.slice(-20).join("\n  ")}`,
      );
    };
    const page = await pane!
      .open({ width: 900, height: 760 }, async (page) => {
        opening = page;
        page.on("pageerror", (error) => said.push(`pageerror ${error.message}`));
        page.on("console", (message) => {
          if (message.type() === "error" || message.type() === "warning")
            said.push(`${message.type()} ${message.text()}`);
        });
        page.on("crash", () => said.push("crash"));
        await installClsRecorder(page);
        if (BUSY > 0) await page.addInitScript(busyLoop, BUSY);
        if (flow === "reload" || flow === "since") {
          await installBoxTrackerOnLoad(page);
          if (seeded)
            await page.addInitScript(SEED, {
              ...seedArgs,
              frames: 10,
              once: true,
            });
        }
      })
      .catch(async (error: unknown) => {
        await tell(error);
        await opening?.close();
        throw error;
      });
    try {
      const report: StepReport[] = [];
      if (flow === "since") {
        await settle(page);
        const composerBefore = await composerBottom(page);
        // A turn lands while the person is away; they come back to the chat (a new document, as a
        // return to a closed pane is) and its attach names what they had read.
        seen.seq = pane!.lastSeq();
        if (seeded) await page.evaluate(() => sessionStorage.setItem("cmuxSeedShift", "1"));
        pane!.recordAway(1, "user_message", { text: `Run the upload suite again. (${turn})`, turnId: `t-${turn}` });
        pane!.recordAway(1, "turn_started", {});
        pane!.recordAway(
          1,
          "agent_message_chunk",
          chunk("The upload suite passed again, twelve of twelve, and the retry cap held at five."),
          "in",
        );
        pane!.recordAway(1, "turn_result", { status: "completed" });
        await page.reload();
        await page.getByText("twelve of twelve").first().waitFor({ state: "attached", timeout: 120_000 });
        // The New line SinceDivider.tsx draws over the first unread turn.
        const drew = await page.locator(".cv-since").count();
        expect(drew).toBeGreaterThan(0);
        await settle(page);
        // The line dissipates once on screen to a reader for SINCE_DWELL_MS (3 s): past it, and settled.
        await pause(3600);
        await settle(page);
        const shift: BoxShift = await page.evaluate(() => window.cmuxBoxTracker!.stop());
        seen.seq = undefined;
        const follow = shift.follow!;
        report.push({
          step: "return",
          stray: follow.worst,
          strays: follow.stray
            .slice(0, 4)
            .map(({ label, dy, dx, follow, frame }) => ({ label, dy, dx, follow, frame })),
          composer: Math.round(Math.abs((await composerBottom(page)) - composerBefore) * 10) / 10,
          cls: await takeCls(page),
        });
      } else if (flow === "reload") {
        await settle(page);
        const composerBefore = await composerBottom(page);
        const rowBefore = await newestRowTop(page);
        if (seeded) await page.evaluate(() => sessionStorage.setItem("cmuxSeedShift", "1"));
        // The tracker starts on the new document's DOMContentLoaded; the clock stops once the chat is
        // back and has held still.
        // The newest row, not Answer 10: by the reload flow the earlier flows' turns push Answer 10 past the
        // transcript's mounted history, and a shelved row (#58987) reads as not visible. A load the runner's
        // network change broke is loaded again (papercutChat.ts loadThroughNetworkChange).
        await loadThroughNetworkChange(
          page,
          () => page.reload(),
          (timeout) => page.locator(TRANSCRIPT_ROW).last().waitFor({ state: "attached", timeout }),
          120_000,
          (line) => console.log(`flow-shift ${engine} ${flow}: ${line}`),
        );
        await settle(page);
        const shift: BoxShift = await page.evaluate(() => window.cmuxBoxTracker!.stop());
        const follow = shift.follow!;
        const back = Math.abs((await newestRowTop(page)) - rowBefore);
        const composer = Math.round(Math.abs((await composerBottom(page)) - composerBefore) * 10) / 10;
        report.push({
          step: "reload",
          // A newest row that comes back elsewhere moved, whatever the frames between showed.
          stray: Math.round(Math.max(follow.worst, back) * 10) / 10,
          strays: [
            ...(back > 0.5
              ? [
                  {
                    label: "newest row's place after the reload",
                    dy: back,
                    dx: 0,
                    follow: 0,
                    frame: -1,
                  },
                ]
              : []),
            ...follow.stray.slice(0, 4).map(({ label, dy, dx, follow, frame }) => ({
              label,
              dy,
              dx,
              follow,
              frame,
            })),
          ],
          composer,
          cls: await takeCls(page),
        });
      } else {
        await installBoxTracker(page);
        // By count, not by set: a flow can draw a row whose text an earlier flow already drew ("/compact").
        const rowsBefore = new Map<string, number>();
        for (const text of await page.locator(TRANSCRIPT_ROW).allInnerTexts())
          rowsBefore.set(text, (rowsBefore.get(text) ?? 0) + 1);
        for (const [index, [step, play]] of flows(turn)[flow].entries()) {
          // The send flow's live line must stay connected right under `Working for` and the reply.
          if (flow === "send" && (step === "send" || step === "reply")) await takeMaxLiveGap(page);
          report.push(await measure(page, step, () => play(pane!, page), seeded && index === 1));
          if (flow === "send" && (step === "send" || step === "reply") && !seeded)
            expect(await takeMaxLiveGap(page)).toBeLessThanOrEqual(24.5);
          if (SHOWS[step]) expect(await page.locator(".acpmux-scroll").innerText()).toMatch(SHOWS[step]!);
        }
        // The flow drew what it plays (a fixture that renders nothing would pass with 0px): rows it did
        // not find (by text: the transcript is virtual, so a count can fall as rows grow and older ones
        // leave the window), and the flow's own text in the transcript.
        const drawn = await page.locator(TRANSCRIPT_ROW).allInnerTexts();
        const seen = new Map<string, number>();
        const added = drawn.filter((text) => {
          seen.set(text, (seen.get(text) ?? 0) + 1);
          return seen.get(text)! > (rowsBefore.get(text) ?? 0);
        });
        // The shrink flow sends nothing: its draft only grows and shrinks the composer.
        if (flow !== "shrink") expect(added.length).toBeGreaterThan(0);
        if (flow !== "shrink") expect(drawn.join("\n")).toContain(DRAWN[flow]);
      }
      for (const entry of report)
        console.log(
          `flow-shift ${engine} ${flow}${seeded ? " (seeded)" : ""} ${entry.step}: stray ${entry.stray}px composer ${entry.composer}px cls ${entry.cls} ${entry.strays
            .slice(0, 2)
            .map((stray) => `${stray.label} ${stray.dy}px`)
            .join("; ")}${entry.cls ? ` cls by ${entry.clsBy?.join("; ")}` : ""}`.slice(0, 700),
        );
      reports[`${engine} ${flow}${seeded ? " seeded" : ""}`] = report;
      return report;
    } catch (error) {
      await tell(error);
      throw error;
    } finally {
      await page.close();
    }
  };

  for (const [engine] of engines)
    describe(engine, () => {
      for (const flow of FLOWS) {
        test(`${flow}: the transcript and the composer stay inside the flow's shift budget`, async () => {
          const budget = { ...BUDGET[flow], ...KNOWN[`${engine} ${flow}`] };
          expect(overBudget(await runFlow(engine, flow, false), budget)).toEqual([]);
        });
        // The control, once per flow (Chromium, or the one engine that launched).
        if (engine === engines[0]![0])
          test(`${flow}: a seeded ${SEED_PX}px jump breaks the budget`, async () => {
            const over = overBudget(await runFlow(engine, flow, true), BUDGET[flow]);
            expect(over.some((line) => line.includes("stray"))).toBe(true);
            expect(over.some((line) => line.includes("composer"))).toBe(true);
          });
      }
    });
});
