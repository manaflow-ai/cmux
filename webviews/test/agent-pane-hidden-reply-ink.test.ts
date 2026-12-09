// cmux-web-test-timeout: 900
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Replies that came while the chat was away paint their text when the reader comes back (Leo,
// 2026-12-08: "this chat your messages unloaded for some reason even though your tool calls were
// kept"). His chat showed every turn's "Worked for" line and notices, and under each a reply's box at
// its full height with no text in it.
//
// Each workspace's chat page stays alive and hides while another shows (shared/pageReveal.ts): WebKit
// runs no frame callbacks for it and suspends its animations; the text stream waits for the page to
// show (direct.ts `nextFrame`) while calls still commit. Here whole turns (prompt, calls, reply, turn
// end) run while the page is away, in each way it can be away: hidden, frames held while it still
// reads visible (an occluded window), and hidden and shown over and over while the turns run. Shown
// again, every reply row in view must paint its words: no ancestor at opacity 0, no ink transparent,
// no entrance stuck paused at its first keyframe. WebKit can also hold a page's frames and its
// animations while it still reads visible, and not give them back: a reply's newest text is drawn in
// `.cv-fresh` spans whose fade starts transparent, so a short reply, all of it fresh, kept its height
// and painted nothing while calls still drew. Each reply must paint its words in that state too, with
// no timer to rescue it: an entrance rests visible until a rendering update starts it (Leo,
// 2026-12-09: "Make entrances end visible by default"; conversation/entranceClock.ts).
// A timeline that stops after a frame started the fades leaves them part way: the words must still
// end at full ink, every entrance at its end (entranceClock.ts `finishByEnd`).
// Locally: CMUX_BROWSER_TESTS=1 bun test test/agent-pane-hidden-reply-ink.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-hidden-reply-ink.test.ts", async () => {
  setDefaultTimeout(900_000);
  const engines: [string, BrowserType][] = [];
  const only = process.env.HIDDEN_INK_ENGINE;
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    if (only && only !== engine[0]) continue;
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch (error) {
      console.warn(`agent-pane-hidden-reply-ink: skipping ${engine[0]}: ${String(error).slice(0, 400)}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("hidden reply ink", () => test("browsers", () => {}));
    return;
  }

  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const { events, session } = papercutEvents({ turns: 12, running: false });
  const answer = (method: string): unknown => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        return { session, lastSeq: events.length, events, hasMore: false };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: events.length };
      default:
        return null;
    }
  };
  let socket: { send(data: string): void } | undefined;
  let seq = events.length;
  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });
  const hear = (dir: string, kind: string, msg: Record<string, unknown>) => {
    seq += 1;
    socket!.send(
      JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/event",
        params: { sessionId: PAPERCUT_CHAT, seq, at: Date.now(), dir, kind, msg },
      }),
    );
  };
  const chunk = (text: string) =>
    hear(
      "in",
      "agent_message_chunk",
      update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } }),
    );
  const call = (id: string) =>
    hear(
      "in",
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: id,
        title: `bun test ${id}`,
        kind: "execute",
        status: "in_progress",
        rawInput: { command: `bun test ${id}` },
      }),
    );
  const callDone = (id: string) =>
    hear("in", "tool_call_update", update({ sessionUpdate: "tool_call_update", toolCallId: id, status: "completed" }));

  const browsers = new Map<string, Browser>();
  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string };
          socket = ws;
          if (message.id !== undefined)
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method) }));
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/", { timeoutMs: 600_000, jobs: 4 });
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Away as WebKit makes a page another workspace covers: frame callbacks wait until it shows (then
  /// run in its first frame) and, unless `occluded`, `visibilityState` reads "hidden" with a
  /// `visibilitychange`. Resize observations wait with them: WebKit delivers them in the same rendering
  /// update as the frame callbacks, so a page that gets no frame gets neither. Installed before the
  /// page's scripts.
  const installAway = (page: Page) =>
    page.addInitScript(() => {
      let away = false;
      let hidden = false;
      const raf = window.requestAnimationFrame.bind(window);
      const caf = window.cancelAnimationFrame.bind(window);
      const waiting = new Map<number, FrameRequestCallback>();
      let ids = 1 << 29;
      window.requestAnimationFrame = (run) => {
        if (!away) return raf(run);
        ids += 1;
        waiting.set(ids, run);
        return ids;
      };
      window.cancelAnimationFrame = (id) => {
        if (!waiting.delete(id)) caf(id);
      };
      const Observer = window.ResizeObserver;
      const heldObservations = new Map<
        ResizeObserver,
        { report: ResizeObserverCallback; entries: Map<Element, ResizeObserverEntry> }
      >();
      window.ResizeObserver = class extends Observer {
        constructor(report: ResizeObserverCallback) {
          super((entries, observer) => {
            if (!away) return report(entries, observer);
            const held = heldObservations.get(observer) ?? { report, entries: new Map() };
            heldObservations.set(observer, held);
            for (const entry of entries) held.entries.set(entry.target, entry);
          });
        }
      };
      Object.defineProperty(document, "visibilityState", {
        configurable: true,
        get: () => (hidden ? "hidden" : "visible"),
      });
      Object.defineProperty(document, "hidden", { configurable: true, get: () => hidden });
      // Animations held as well: each new one stays at its start, as on a page whose animations WebKit
      // suspended (read as the DOM changes, before any frame could move it on).
      let frozen = false;
      const hold = () => {
        if (!frozen) return;
        for (const animation of document.getAnimations()) if (animation.playState !== "paused") animation.pause();
      };
      new MutationObserver(hold).observe(document, {
        subtree: true,
        childList: true,
        characterData: true,
        attributes: true,
      });
      (window as unknown as { inkFreeze: (on: boolean) => void }).inkFreeze = (on) => {
        frozen = on;
        hold();
      };
      (window as unknown as { inkAway: (next: boolean, occluded: boolean) => void }).inkAway = (next, occluded) => {
        away = next;
        const wasHidden = hidden;
        hidden = next && !occluded;
        if (wasHidden !== hidden) document.dispatchEvent(new Event("visibilitychange"));
        if (!next) {
          const due = [...waiting.values()];
          waiting.clear();
          for (const run of due) raf(run);
          const observed = [...heldObservations];
          heldObservations.clear();
          if (observed.length)
            raf(() => {
              for (const [observer, { report, entries }] of observed) report([...entries.values()], observer);
            });
        }
      };
    });
  const setAway = (page: Page, away: boolean, occluded = false) =>
    page.evaluate(
      ([away, occluded]) =>
        (window as unknown as { inkAway: (next: boolean, occluded: boolean) => void }).inkAway(away, occluded),
      [away, occluded] as const,
    );

  /// Each reply row in view: whether its words paint, and why not.
  const readInk = () => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const view = scroller.getBoundingClientRect();
    const alpha = (color: string) => {
      if (color === "transparent") return 0;
      const match = color.match(/rgba?\(([^)]+)\)/) ?? color.match(/color\([^ ]+ ([^)]+)\)/);
      if (!match) return 1;
      const parts = match[1]!.split(/[ ,/]+/).filter(Boolean);
      return parts.length >= 4 ? Number(parts[3]) : 1;
    };
    const rows = [...scroller.querySelectorAll<HTMLElement>(".acpmux-row.acpmux-assistant")];
    return rows
      .map((row) => ({ row, box: row.getBoundingClientRect() }))
      .filter(({ box }) => box.bottom > view.top + 4 && box.top < view.bottom - 4 && box.height > 4)
      .map(({ row, box }) => {
        const text = (row.textContent ?? "").trim();
        let opacity = 1;
        const faded: string[] = [];
        for (let node: HTMLElement | null = row; node && node !== scroller; node = node.parentElement) {
          const value = Number(getComputedStyle(node).opacity);
          if (value < 0.99) faded.push(`${node.className.toString().split(" ").slice(0, 2).join(".")}=${value}`);
          opacity *= value;
        }
        // Inside the row too: the presentation wrapper and the Markdown blocks.
        let innerMin = 1;
        const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT);
        let inkless = 0;
        let words = 0;
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          if (!node.textContent?.trim()) continue;
          words += 1;
          let ink = 1;
          for (let el = node.parentElement; el && el !== row; el = el.parentElement) {
            const style = getComputedStyle(el);
            ink *= Number(style.opacity);
            if (Number(style.opacity) < 0.99)
              faded.push(`${el.className.toString().split(" ").slice(0, 2).join(".")}=${style.opacity}`);
          }
          innerMin = Math.min(innerMin, ink);
          const color = getComputedStyle(node.parentElement!).color;
          if (ink * alpha(color) < 0.05) inkless += 1;
        }
        // Entrances stopped short of their end: frozen part way, they leave the words at part ink.
        const short = row.getAnimations({ subtree: true }).filter((animation) => {
          if (animation.playState === "finished" || animation.playState === "idle") return false;
          const end = Number(animation.effect?.getComputedTiming().endTime);
          return Number.isFinite(end) && end > 0 && Number(animation.currentTime ?? 0) < end;
        }).length;
        const anims = row
          .getAnimations({ subtree: true })
          .filter((animation) => animation.playState !== "finished")
          .map((animation) => {
            const target = (animation.effect as KeyframeEffect | null)?.target as HTMLElement | null;
            return `${target?.className?.toString().split(" ")[0] ?? "?"}:${(animation as CSSAnimation).animationName ?? "waapi"}:${animation.playState}@${String(animation.currentTime)}`;
          });
        return {
          id: row.dataset.rowId ?? "",
          top: Math.round(box.top - view.top),
          height: Math.round(box.height),
          chars: text.length,
          words,
          inkless,
          opacity: Number((opacity * innerMin).toFixed(3)),
          cv: getComputedStyle(row).contentVisibility,
          faded: [...new Set(faded)].slice(0, 6),
          anims: anims.slice(0, 6),
          short,
          blank: text.length > 0 && (opacity * innerMin < 0.05 || inkless * 2 > words),
        };
      });
  };

  // fixed-wait: wall time is the behavior: chunks arrive over time, and an away page gets no frames to wait on.
  const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

  async function open(name: string) {
    const page = await browsers.get(name)!.newPage({ viewport: { width: 980, height: 1100 } });
    await installAway(page);
    await page.addInitScript(`window.readInk = ${readInk.toString()}`);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${PAPERCUT_CHAT}`,
    );
    await page.getByText("Answer 12:", { exact: false }).waitFor({ timeout: 120_000 });
    await pause(1500);
    return page;
  }

  const LINE = "The parser keeps every token's span, and the checker reads them back in order.";
  /// One whole turn: a prompt, a call, words, another call, the reply, the turn's end.
  async function turn(n: number, between: () => Promise<unknown>) {
    hear("mux", "user_message", { text: `Question ${n}`, promptId: `p-${n}`, turnId: `t-${n}` });
    hear("mux", "turn_started", {});
    call(`a${n}`);
    await between();
    chunk(`Checking ${n}. `);
    await between();
    callDone(`a${n}`);
    call(`b${n}`);
    await between();
    callDone(`b${n}`);
    for (let k = 0; k < 4; k++) {
      chunk(`Reply ${n}, part ${k}: ${LINE}\n\n`);
      await between();
    }
    hear("mux", "turn_result", { status: "completed" });
    await between();
  }

  /// `full`: every entrance must reach its end, not only paint some ink.
  type Mode = { name: string; run: (page: Page) => Promise<unknown>; full?: boolean };
  const tick = () => pause(60);
  const modes: Mode[] = [
    {
      name: "in view throughout (control)",
      run: async () => {
        for (let n = 13; n <= 15; n++) await turn(n, tick);
      },
    },
    {
      name: "hidden while three turns run",
      run: async (page) => {
        await setAway(page, true);
        for (let n = 13; n <= 15; n++) await turn(n, tick);
        await pause(800);
        await setAway(page, false);
      },
    },
    {
      name: "frames held, still visible (occluded), while three turns run",
      run: async (page) => {
        await setAway(page, true, true);
        for (let n = 13; n <= 15; n++) await turn(n, tick);
        await pause(800);
        await setAway(page, false);
      },
    },
    {
      name: "hidden and shown over and over while three turns run",
      run: async (page) => {
        let away = false;
        const flip = async () => {
          away = !away;
          await setAway(page, away);
          await pause(40);
        };
        for (let n = 13; n <= 15; n++) await turn(n, flip);
        await setAway(page, false);
      },
    },
    {
      name: "frames and animations held while it reads visible, never given back",
      run: async (page) => {
        await setAway(page, true, true);
        await page.evaluate(() => (window as unknown as { inkFreeze: (on: boolean) => void }).inkFreeze(true));
        for (let n = 13; n <= 15; n++) await turn(n, tick);
      },
    },
    {
      // The milder form: frames start the fades, then the frames and the timeline stop part way
      // through the last reply's fades and never come back. The words must end at full ink.
      name: "frames and animations stopped mid-fade, never given back",
      full: true,
      run: async (page) => {
        await page.evaluate(() => {
          const watch = new MutationObserver(() => {
            if (!document.body.textContent?.includes("Reply 15, part 3")) return;
            watch.disconnect();
            setTimeout(() => {
              (window as unknown as { inkAway: (a: boolean, o: boolean) => void }).inkAway(true, true);
              (window as unknown as { inkFreeze: (on: boolean) => void }).inkFreeze(true);
            }, 40);
          });
          watch.observe(document.body, { subtree: true, childList: true, characterData: true });
        });
        for (let n = 13; n <= 15; n++) await turn(n, tick);
      },
    },
    {
      name: "shown mid-reply, hidden again before its first frame",
      run: async (page) => {
        for (let n = 13; n <= 15; n++)
          await turn(n, async () => {
            await setAway(page, true);
            await pause(30);
            await page.evaluate(
              () =>
                new Promise<void>((resolve) => {
                  (window as unknown as { inkAway: (a: boolean, o: boolean) => void }).inkAway(false, false);
                  (window as unknown as { inkAway: (a: boolean, o: boolean) => void }).inkAway(true, false);
                  resolve();
                }),
            );
            await pause(30);
          });
        await pause(800);
        await setAway(page, false);
      },
    },
  ];

  for (const [engine] of engines)
    describe(engine, () => {
      for (const mode of modes)
        test(`${mode.name}: every reply in view paints its words`, async () => {
          seq = events.length;
          const page = await open(engine);
          await mode.run(page);
          await page.getByText("Reply 15, part 3", { exact: false }).waitFor({ state: "attached", timeout: 60_000 });
          // Shown: past every entrance and fade (the longest is 400 ms).
          await pause(2500);
          const rows = (await page.evaluate(() => (window as unknown as { readInk: () => unknown[] }).readInk())) as {
            id: string;
            blank: boolean;
            short: number;
          }[];
          console.log(`${engine} | ${mode.name}\n${rows.map((row) => JSON.stringify(row)).join("\n")}`);
          // CI keeps a picture of each case (cmux-ci test --artifact).
          const out = process.env.FAST_CHECKS_OUT;
          if (out)
            await page.screenshot({
              path: path.join(out, `${engine}-${mode.name.replace(/[^a-z0-9]+/gi, "-").toLowerCase()}.png`),
            });
          expect(rows.length).toBeGreaterThan(0);
          expect(rows.filter((row) => row.blank)).toEqual([]);
          if (mode.full) expect(rows.filter((row) => row.short > 0)).toEqual([]);
          await page.close();
        });
    });
});
