// cmux-web-test-timeout: 900
// The transcript's lines move as one motion with the composer, too (Leo, 2026-12-12: "there are many more
// cases like this, esp with the "new" line break thing and centered timestamps that we nede to catch.").
// composer-moves-as-one-browser.test.ts judges lines and an attachment under a short reply. This judges the
// rest of the class on the same frames and the same judge (src/layout/oneMotion.ts, `split` 0):
// - a chat last used over an hour ago, so the next prompt opens a turn under a centered timestamp
//   (conversation/DateLine.tsx): the send, its echo and its reply each move the layout once, the
//   timestamp row with the rest;
// - new lines (Shift+Enter) and a soft-wrapped line typed and cleared under that timestamp;
// - a return to a chat that worked while away: "New since you looked" (conversation/SinceDivider.tsx) draws
//   over the gap, the daemon's recap arrives a moment later and draws under it, then the line dissipates;
// each on the three lists that can draw the chat, in Chromium and WebKit.
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { judgeOneMotion } from "../src/layout/oneMotion";
import { installRenderedFrames } from "./support/renderedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("transcript-lines-move-as-one.browser.test.ts", async () => {
  setDefaultTimeout(540_000);
  const engines = Object.entries({ chromium, webkit });
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const SESSION = "0190a000-0000-7000-8000-0000000000d8";
  let working = false;
  const summary = () => ({
    sessionId: SESSION,
    cwd: "/home/dev/sun",
    title: "Dock",
    harness: "claude",
    family: "claude",
    status: working ? "working" : "idle",
    steering: true,
    queuePaused: false,
    queued: 0,
    queue: [],
    turnCount: 1,
    updatedAt: Date.now(),
  });
  type Event = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
  let events: Event[] = [];
  /// Event time: `behind` ms before now while the history is written (a chat last used hours ago).
  let behind = 0;
  const record = (dir: string, kind: string, msg: Record<string, unknown>) => {
    const event = { sessionId: SESSION, seq: events.length + 1, at: Date.now() - behind, dir, kind, msg };
    events.push(event);
    return event;
  };
  let opened = 0;
  /// The person's read cursor acpmux keeps (`readThrough`): set, a return draws "New since you looked".
  let readThrough: number | undefined;
  /// The seq the person last read through: the end of the long first turn.
  let firstTurnEnd = 0;
  const chunk = (text: string) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
  });
  /// A long first turn and a short second one, both `hoursAgo` old; `tools`: the second ends on tool calls,
  /// `running`: it is still working.
  const history = (hoursAgo: number, tools = false, running = false) => {
    events = [];
    behind = hoursAgo * 36e5;
    record("mux", "user_message", { text: "Fill the view", promptId: "p-0" });
    record("mux", "turn_started", {});
    for (let index = 0; index < 14; index++)
      record("in", "agent_message_chunk", chunk(`History paragraph ${index}. Words that fill the view.\n\n`));
    firstTurnEnd = record("mux", "turn_result", { status: "completed" }).seq;
    record("mux", "user_message", { text: "Earlier question", promptId: "p-1" });
    record("mux", "turn_started", {});
    record("in", "agent_message_chunk", chunk("Earlier answer."));
    if (tools) {
      // The turn ends on tool calls with output, the last one at the bottom of the view.
      for (let index = 0; index < 4; index++) {
        const toolCallId = `tool-${index}`;
        record("in", "tool_call", {
          method: "session/update",
          params: {
            sessionId: "agent-1",
            update: {
              sessionUpdate: "tool_call",
              toolCallId,
              title: `rg -n 'paint' src/pane-${index}`,
              kind: "execute",
              status: "in_progress",
              rawInput: { command: `rg -n 'paint' src/pane-${index}` },
            },
          },
        });
        const output = Array.from(
          { length: 14 },
          (_, line) => `src/pane-${index}/view.ts:${line + 1}: paint line ${line}`,
        );
        record("in", "tool_call_update", {
          method: "session/update",
          params: {
            sessionId: "agent-1",
            update: {
              sessionUpdate: "tool_call_update",
              toolCallId,
              status: "completed",
              content: [{ type: "content", content: { type: "text", text: output.join("\n") } }],
              rawOutput: { exit_code: 0 },
            },
          },
        });
      }
    }
    record("mux", "turn_result", { status: "completed" });
    if (running) {
      // The next turn is running under it: its live line is the last row, the calls just above it.
      record("mux", "user_message", { text: "Go on", promptId: "p-2" });
      record("mux", "turn_started", {});
    }
    behind = 0;
    opened = events.length;
  };
  history(3);
  let socket: { send(data: string): void } | undefined;
  function answer(method: string, params: Record<string, unknown> | undefined): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach":
        return {
          session: summary(),
          lastSeq: opened,
          events: events.slice(0, opened),
          ...(readThrough === undefined ? {} : { readThrough }),
        };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: events.length };
      case "_acpmux/process/list":
        return {
          processes: [],
        };
      case "session/prompt": {
        // The daemon records the person's prompt as acpmux does, a little later (its echo).
        const prompt = (params?.prompt as { type: string; text?: string }[] | undefined) ?? [];
        const text = prompt.map((block) => block.text ?? "").join("");
        const meta = params?._meta as { acpmux?: { promptId?: string } } | undefined;
        const promptId = meta?.acpmux?.promptId ?? `p-${events.length}`;
        setTimeout(() => {
          const event = record("mux", "user_message", { text, promptId });
          socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
        }, 60);
        return { stopReason: "end_turn" };
      }
      default:
        return null;
    }
  }

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as {
            id?: number;
            method: string;
            params?: Record<string, unknown>;
          };
          if (message.method === "_acpmux/attach") socket = ws;
          if (message.id !== undefined)
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params) }));
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    // A fresh worker transforms some 2,500 modules cold: 100 s (the default) ran out twice on the pool.
    await warmViteServer(vite, "/", { timeoutMs: 300_000 });
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Samples each painted frame: the composer box's top and bottom, its controls row, each row on screen.
  const probe = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __log: Record<string, number>[]; __stop: () => void };
      w.__log = [];
      (w as unknown as { __dom: string[] }).__dom = [];
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      // Mutations under the list and the dock each frame: a frame that renders the transcript shows here.
      let mutations = 0;
      const who = ((window as unknown as { __who: Record<string, number> }).__who = {});
      new MutationObserver((records) => {
        mutations += records.length;
        for (const record of records) {
          const node = record.target as Element;
          const flag =
            record.attributeName === "data-layout-flag" ? `=${(node as HTMLElement).dataset?.layoutFlag ?? "-"}` : "";
          const key = `${record.type}:${record.attributeName ?? ""}${flag}:${node.nodeType === 1 ? `${node.tagName}.${String(node.className).split(" ")[0]}` : node.parentElement?.className}`;
          who[key] = (who[key] ?? 0) + 1;
        }
      }).observe(scroller.parentElement ?? scroller, {
        subtree: true,
        childList: true,
        attributes: true,
        characterData: true,
      });
      // Read in the frame's own render (its last resize-observer round), not in a task after it: a
      // commit or an animation clock that moved after the paint read as a frame that never painted
      // (a late header's tile drew 15.9 px a frame early, then held: support/renderedFrames.ts).
      w.__stop = window.cmuxFrameSnapshots<Record<string, number>>(
        (time) => {
          // The changes the test made by this frame (`nextChange`): the judge's burst ends at each.
          const frame: Record<string, number> = {
            "dbg.t": time,
            "dbg.change": (window as unknown as { __change?: number }).__change ?? 0,
          };
          const thread = document.querySelector<HTMLElement>(".acpmux-thread");
          if (thread) {
            const style = getComputedStyle(thread);
            frame["dbg.threadY"] = Number.parseFloat(style.translate.split(" ")[1] ?? "") || 0;
            frame["dbg.fieldOffset"] = style.transform === "none" ? 0 : new DOMMatrix(style.transform).m42;
          }
          const box = document.querySelector<HTMLElement>(".acpmux-composer-box");
          if (box) {
            const rect = box.getBoundingClientRect();
            frame["composer.top"] = rect.top;
            frame["composer.bottom"] = rect.bottom;
            const controls = box.querySelector<HTMLElement>(".acpmux-send");
            if (controls) frame["composer.controls"] = controls.getBoundingClientRect().top;
            const text = box.querySelector<HTMLElement>(".ProseMirror > :first-child");
            if (text) frame["composer.text"] = text.getBoundingClientRect().top;
            // Read for a split's account only (`dbg.`: never judged): the field's scroll and heights.
            const field = box.querySelector<HTMLElement>(".acpmux-md-field");
            if (field) {
              frame["dbg.fieldBottom"] = field.getBoundingClientRect().bottom;
              frame["dbg.fieldScroll"] = field.scrollTop;
              frame["dbg.fieldHeight"] = field.getBoundingClientRect().height;
              frame["dbg.fieldScrollHeight"] = field.scrollHeight;
            }
            const pm = box.querySelector<HTMLElement>(".ProseMirror");
            if (pm) {
              // What the draft holds this frame, to tell a second edit from a second motion of one.
              frame["dbg.textLength"] = pm.textContent?.length ?? 0;
              frame["dbg.breaks"] = pm.querySelectorAll("br").length;
              frame["dbg.textHeight"] = pm.getBoundingClientRect().height;
              // The draft's markup each time its height changes, for a split's account.
              const dom = w as unknown as { __dom: string[]; __domHeight?: number };
              if (dom.__domHeight !== frame["dbg.textHeight"]) {
                dom.__domHeight = frame["dbg.textHeight"];
                dom.__dom.push(`${w.__log.length}: ${pm.innerHTML.slice(0, 600)}`);
              }
              frame["dbg.pmBottom"] = pm.getBoundingClientRect().bottom;
              frame["dbg.pmTop"] = pm.getBoundingClientRect().top;
              const tile = pm.querySelector<HTMLElement>("[data-inline-attachment]");
              if (tile) {
                frame["dbg.tileHeight"] = tile.getBoundingClientRect().height;
                frame["dbg.tileImage"] = tile.querySelector("img") ? 1 : 0;
              }
            }
          }
          const dock = document.querySelector<HTMLElement>(".acpmux-composer-dock, .acpmux-dock");
          if (dock) frame["dbg.dockHeight"] = dock.getBoundingClientRect().height;
          frame["dbg.mutations"] = mutations;
          mutations = 0;
          frame["dbg.viewStyle"] = scroller.style.cssText.length;
          frame["dbg.listScroll"] = scroller.scrollTop;
          // A disclosure's header (a tool call's), judged: the reader's click holds it where it is.
          const heads = scroller.querySelectorAll<HTMLElement>(".cv-tool.is-toggle, .cv-worked.is-toggle");
          heads.forEach((head, index) => {
            const rect = head.getBoundingClientRect();
            if (rect.height > 0.5) frame[`head:${index}`] = rect.top;
          });
          // The list's own scroll offset, judged, while a disclosure opens: a jump down and back is a split.
          if ((window as unknown as { __judgeScroll?: boolean }).__judgeScroll)
            frame["list.scroll"] = scroller.scrollTop;
          frame["dbg.listScrollHeight"] = scroller.scrollHeight;
          const view = scroller.getBoundingClientRect();
          for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-thread > .acpmux-row, [data-row-id]")) {
            const id = row.getAttribute("data-row-id");
            if (!id) continue;
            const rect = row.getBoundingClientRect();
            if (rect.height > 0.5 && rect.bottom > view.top && rect.top < view.bottom) frame[`row:${id}`] = rect.top;
          }
          return frame;
        },
        (frame) => {
          w.__log.push(frame);
        },
      );
    });
  /// Marks the start of the test's next change: frames drawn from here on are its motion (`splitsOf`).
  const nextChange = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __change?: number };
      w.__change = (w.__change ?? 0) + 1;
    });
  /// Stops sampling and judges the frames: each box's track, frame by frame (absent: undefined).
  const judge = async (page: Page, label: string) => {
    const log = await page.evaluate(() => {
      const w = window as unknown as { __log: Record<string, number>[]; __stop: () => void };
      w.__stop();
      return w.__log;
    });
    const dom = await page.evaluate(() => (window as unknown as { __dom?: string[] }).__dom ?? []);
    const names = new Set(log.flatMap((frame) => Object.keys(frame)));
    const tracks = new Map<string, (number | undefined)[]>();
    for (const name of names)
      tracks.set(
        name,
        log.map((frame) => frame[name]),
      );
    const judged = new Map([...tracks].filter(([name]) => !name.startsWith("dbg.")));
    const verdict = judgeOneMotion(judged as Map<string, number[]>, tracks.get("dbg.t"), tracks.get("dbg.change"));
    // Each split's account: its track and the field's and list's numbers around the frame it split at.
    const round = (value: number | undefined) => (value === undefined ? null : Math.round(value * 100) / 100);
    const who = await page.evaluate(() => (window as unknown as { __who?: Record<string, number> }).__who ?? {});
    console.log(
      `MOVES_AS_ONE_WHO ${JSON.stringify({
        label,
        who: Object.entries(who)
          .sort((x, y) => y[1] - x[1])
          .slice(0, 10),
      })}`,
    );
    // The page's pace while it moved: long frames, and the most DOM changes one frame drew (dbg).
    const times = tracks.get("dbg.t") ?? [];
    const gaps = times.slice(1).map((time, index) => (time ?? 0) - (times[index] ?? 0));
    const changes = (tracks.get("dbg.mutations") ?? []).map((value) => value ?? 0);
    console.log(
      `MOVES_AS_ONE_PACE ${JSON.stringify({ label, longFrames: gaps.filter((gap) => gap > 50).length, maxFrame: Math.round(Math.max(0, ...gaps)), maxMutations: Math.max(0, ...changes), mutationFrames: changes.filter((count) => count > 0).length })}`,
    );
    if (verdict.splits.length) console.log(`MOVES_AS_ONE_DOM ${JSON.stringify({ label, dom: dom.slice(0, 12) })}`);
    for (const split of verdict.splits.slice(0, 3)) {
      const from = Math.max(0, split.frame - 12);
      const around: Record<string, (number | null)[]> = {};
      for (const name of [
        split.label,
        "composer.top",
        "composer.text",
        ...[...names].filter((n) => n.startsWith("dbg.")),
      ])
        around[name] = (tracks.get(name) ?? []).slice(from, split.frame + 10).map(round);
      console.log(
        `MOVES_AS_ONE_SPLIT ${JSON.stringify({ label, split: split.label, frame: split.frame, from, around })}`,
      );
    }
    const moved = [...tracks].filter(([name, track]) => {
      const seen = track.filter((value): value is number => value !== undefined);
      return name.startsWith("row:") && seen.length > 1 && Math.max(...seen) - Math.min(...seen) > 0.5;
    }).length;
    console.log(
      `MOVES_AS_ONE ${JSON.stringify({ label, frames: log.length, split: verdict.split, rowsMoved: moved, splits: verdict.splits.slice(0, 6) })}`,
    );
    // No reply streams during these edits. A chase on the shipped thread can lag the
    // field monotonically and evade a split detector, so also check the independent offset.
    const chase = Math.max(0, ...(tracks.get("dbg.threadY") ?? []).map((y) => Math.abs(y ?? 0)));
    return { frames: log.length, chase, ...verdict };
  };

  const send = (kind: string, msg: Record<string, unknown>) => {
    const event = record(kind === "agent_message_chunk" ? "in" : "mux", kind, msg);
    socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
  };
  const open = async (page: Page, hash: string | undefined) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}${hash ? `&${hash}` : ""}`,
    );
    await page.getByText("Earlier answer.").waitFor();
    // fixed-wait: the opened chat settles.
    await page.waitForTimeout(600);
    await page.locator(".acpmux-composer-box .ProseMirror").first().click();
  };

  const LISTS = { tanstack: undefined, anchored: "tanstackVirtual=0", shipped: "anchoredList=0" } as const;
  for (const [name] of engines)
    for (const [list, hash] of Object.entries(LISTS))
      test(`${name}, ${list} list: a prompt under a centered timestamp, its reply, new lines and a wrapped line each move the layout as one`, async () => {
        history(3);
        const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
        await installRenderedFrames(page);
        await open(page, hash);
        const results: Awaited<ReturnType<typeof judge>>[] = [];
        // The send: the prompt, over an hour after the last answer, opens a turn under a timestamp. The
        // daemon's echo comes 60 ms later, the reply after that.
        await page.keyboard.type("Next question", { delay: 5 });
        await probe(page);
        await page.keyboard.press("Enter");
        await page.locator(".cv-user__bubble", { hasText: "Next question" }).first().waitFor({ timeout: 30_000 });
        await page.locator(".cv-date-line").last().waitFor({ timeout: 10_000 });
        // fixed-wait: the send's motion comes to rest before the reply.
        await page.waitForTimeout(700);
        results.push(await judge(page, `${name}/${list}/dated-send`));
        await probe(page);
        send("turn_started", {});
        send("agent_message_chunk", chunk("Next answer."));
        send("turn_result", { status: "completed" });
        await page.getByText("Next answer.").waitFor();
        // fixed-wait: the reply's motion and the turn's end come to rest.
        await page.waitForTimeout(1500);
        results.push(await judge(page, `${name}/${list}/dated-reply`));
        const dated = await page.locator(".cv-date-line").count();
        // New lines, then taken back, under the timestamp: each line its own change.
        await page.locator(".acpmux-composer-box .ProseMirror").first().click();
        await probe(page);
        for (const line of ["One", "Two", "Three"]) {
          await nextChange(page);
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.type(line, { delay: 5 });
          // fixed-wait: a person's pace between lines.
          await page.waitForTimeout(400);
        }
        for (const line of ["Three", "Two", "One"]) {
          await nextChange(page);
          for (let k = 0; k <= line.length; k++) await page.keyboard.press("Backspace");
          // fixed-wait: a person's pace between lines.
          await page.waitForTimeout(400);
        }
        results.push(await judge(page, `${name}/${list}/dated-lines`));
        // A line that soft-wraps twice as it is typed, then cleared at once.
        await probe(page);
        await page.keyboard.type(
          "A long thought that keeps going past the edge of the field so it wraps onto a second line and then onto a third line as the words keep coming in at a steady pace",
          { delay: 2 },
        );
        // fixed-wait: the last wrap's motion comes to rest.
        await page.waitForTimeout(500);
        await page.keyboard.press(process.platform === "darwin" ? "Meta+A" : "Control+A");
        await page.keyboard.press("Backspace");
        // fixed-wait: the clear's motion comes to rest.
        await page.waitForTimeout(700);
        results.push(await judge(page, `${name}/${list}/wrap`));
        await page.close();
        expect(dated).toBeGreaterThan(0);
        for (const result of results) {
          expect(result.frames).toBeGreaterThan(20);
          expect(result.splits).toEqual([]);
        }
      });
  for (const [name] of engines)
    for (const [list, hash] of Object.entries(LISTS))
      test(`${name}, ${list} list: a return's unread line, its late recap and its dissipation each move the layout as one`, async () => {
        history(0);
        readThrough = firstTurnEnd;
        const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
        try {
          await installRenderedFrames(page);
          await open(page, hash);
          await probe(page);
          // The daemon's recap of the time away comes after the page drew the return (hub/away_recap.rs).
          send("recap", { text: "While you were away the agent answered one earlier question.", since: firstTurnEnd });
          await page.getByText("While you were away").first().waitFor({ timeout: 10_000 });
          // fixed-wait: the recap's arrival and the line's dwell and dissipation (SINCE_DWELL_MS 3000) come to rest.
          await page.waitForTimeout(4500);
          const result = await judge(page, `${name}/${list}/return`);
          const since = await page.locator(".cv-since").count();
          expect(since).toBeGreaterThan(0);
          expect(result.frames).toBeGreaterThan(20);
          expect(result.splits).toEqual([]);
        } finally {
          readThrough = undefined;
          await page.close();
        }
      });
  // ask-ae2b2a8a50: at the bottom of a chat, opening a tool call's output jumped the view down and snapped it
  // back. The header the reader clicked stays where it is while its output opens under it
  // (conversation/useAnchoredCollapse.ts), with no jump of the scroll offset, open and closed again, idle
  // and while the turn is still working.
  for (const [name] of engines)
    for (const [list, hash] of Object.entries(LISTS))
      test(`${name}, ${list} list: opening and closing a tool call at the bottom moves nothing but its output`, async () => {
        const results: (Awaited<ReturnType<typeof judge>> & { step: string; drift: number })[] = [];
        for (const state of ["idle", "working"] as const) {
          working = state === "working";
          history(0, true, working);
          // A page per state: the same URL again is a same-document navigation in Chromium, which kept
          // the idle state's chat and never drew the running one.
          const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
          await installRenderedFrames(page);
          await open(page, hash);
          await page.evaluate(() => {
            (window as unknown as { __judgeScroll?: boolean }).__judgeScroll = true;
          });
          // A finished turn folds its calls under "Worked for", and four commands under "Ran 4 commands": each
          // disclosure at the bottom opens in turn, then the last command's output, then each closes again.
          // Each step names its own header (a locator's `.last()` re-resolves once a fold adds headers).
          // The ended turn's "Worked for" (a button); a running turn's live line keeps the same classes on a div.
          const worked = ".acpmux-scroll button.cv-worked.is-toggle";
          const group = ".acpmux-scroll .cv-tool.is-toggle.is-run";
          const call = ".acpmux-scroll .cv-tool.is-toggle:not(.is-run)";
          const steps: [string, string][] = [
            ["worked-open", worked],
            ["group-open", group],
            ["open", call],
            ["close", call],
            ["group-close", group],
            ["worked-close", worked],
          ];
          for (const [step, selector] of steps) {
            const head = page.locator(selector).last();
            if (!step.endsWith("open") || step === "open") {
              await head.waitFor({ timeout: 8000 }).catch(async (error) => {
                const shape = await page.evaluate(() =>
                  [...document.querySelectorAll(".acpmux-scroll [data-row-id]")].map(
                    (row) =>
                      `${row.getAttribute("data-row-id")}: ${[...row.querySelectorAll("[class]")]
                        .slice(0, 6)
                        .map((n) => `${n.tagName}.${String(n.className).replace(/ /g, ".")}`)
                        .join(" ")}`,
                  ),
                );
                console.log(`MOVES_AS_ONE_ROWS ${JSON.stringify(shape)}`);
                throw error;
              });
            } else if (
              !(await head.waitFor({ timeout: 6000 }).then(
                () => true,
                () => false,
              ))
            )
              continue;
            // At the bottom, following it: the list scrolled to its end and settled.
            await page.evaluate(() => {
              const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
              scroller.scrollTop = scroller.scrollHeight;
            });
            // fixed-wait: the scroll to the end settles.
            await page.waitForTimeout(400);
            const box = (await head.boundingBox())!;
            const x = box.x + Math.min(box.width / 2, 120);
            const y = box.y + box.height / 2;
            // The reader's click, where the header is drawn (no scroll into view of the harness's own).
            const hit = await page.evaluate(
              ([sel, px, py]) => {
                const heads = document.querySelectorAll(sel as string);
                return Boolean(
                  heads[heads.length - 1]?.contains(document.elementFromPoint(px as number, py as number)),
                );
              },
              [selector, x, y] as const,
            );
            expect(hit).toBe(true);
            const expanded = () =>
              page.evaluate((sel) => {
                const heads = document.querySelectorAll(sel);
                const head = heads[heads.length - 1];
                return `${head?.querySelector("[aria-expanded]")?.getAttribute("aria-expanded") ?? head?.getAttribute("aria-expanded")}|tools=${document.querySelectorAll(".acpmux-scroll .cv-tool").length}|${head?.outerHTML.slice(0, 160)}`;
              }, selector);
            const was = await expanded();
            await probe(page);
            await page.mouse.click(x, y);
            // fixed-wait: the fold plays and the rows settle.
            await page.waitForTimeout(900);
            const result = await judge(page, `${name}/${list}/${state}/${step}`);
            const now = await expanded();
            console.log(
              `MOVES_AS_ONE_CLICK ${JSON.stringify({ label: `${name}/${list}/${state}/${step}`, was, now })}`,
            );
            const after = (await head.boundingBox())!.y;
            console.log(
              `MOVES_AS_ONE_HEAD ${JSON.stringify({ label: `${name}/${list}/${state}/${step}`, before: box.y, after })}`,
            );
            // An open holds its header where it was clicked. A close at the very end pins the bottom and
            // pulls what is above it down (Leo, 2026-11-03), so only its motion is judged.
            // The click took: the header the reader clicked changed its state.
            expect({ step, toggled: was.split("|")[0] !== now.split("|")[0] }).toEqual({ step, toggled: true });
            results.push({ ...result, step, drift: step.endsWith("open") ? Math.abs(after - box.y) : 0 });
          }
          await page.close();
        }
        working = false;
        for (const result of results) {
          // WebKit paints only frames that change: a fold that lands fast draws few.
          expect(result.frames).toBeGreaterThan(2);
          expect({ step: result.step, splits: result.splits }).toEqual({ step: result.step, splits: [] });
          expect({ step: result.step, drift: result.drift < 1 }).toEqual({ step: result.step, drift: true });
        }
      });
});
