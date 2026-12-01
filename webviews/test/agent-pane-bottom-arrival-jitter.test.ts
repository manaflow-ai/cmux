// cmux-web-test-timeout: 300
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A chat at rest at its bottom stays still when new rows come in (Leo, 2026-10-21: "at the very bottom
// ... when we're at the bottom and the new stuff sends in, it still jitters. We need to have that
// padding fix in"). The chat's last turn has ended and the view rests at its latest row; then a new turn
// comes in (its prompt, the agent's working line, a short reply, the end-of-turn footer), with and
// without a wait on the model before the reply. On every painted frame no row the reader sees moves
// down: rows only rise as new ones come under them. At rest, the gap between the last row and the
// composer is the same before and after.
//
// The page is the pane's dev entry with its browser host, talking JSON-RPC to a stand-in acpmux daemon
// (as agent-pane-stream-jitter.test.ts). Set CMUX_BOTTOM_ARRIVAL_DUMP=prefix to keep the frames.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { writeFileSync } from "node:fs";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-bottom-arrival-jitter.test.ts", async () => {
  setDefaultTimeout(180_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`agent-pane-bottom-arrival-jitter: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("bottom arrival jitter", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const SESSION = "0190a000-0000-7000-8000-0000000000d1";
  let status = "idle";
  const summary = () => ({
    sessionId: SESSION,
    cwd: "/home/dev/sun",
    title: "Bottom",
    harness: "claude",
    family: "claude",
    status,
    steering: true,
    queuePaused: false,
    queued: 0,
    queue: [],
    turnCount: 1,
    updatedAt: Date.now(),
  });
  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });
  const chunk = (text: string) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
  type Event = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
  const events: Event[] = [];
  const record = (dir: string, kind: string, msg: Record<string, unknown>): Event => {
    const event = { sessionId: SESSION, seq: events.length + 1, at: Date.now(), dir, kind, msg };
    events.push(event);
    return event;
  };
  // Finished turns that fill the view, so the chat opens at its latest row with a footer under it.
  for (let turn = 0; turn < 4; turn++) {
    record("mux", "user_message", { text: `Earlier question ${turn}`, promptId: `h-${turn}` });
    record("mux", "turn_started", {});
    for (let index = 0; index < 5; index++)
      record("in", "agent_message_chunk", chunk(`History ${turn}.${index}: words that fill the view.\n\n`));
    record("mux", "turn_result", { status: "completed" });
  }
  const opened = events.length;

  function answer(method: string): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach":
        return { session: summary(), lastSeq: opened, events: events.slice(0, opened) };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: events.length };
      default:
        return null;
    }
  }

  let socket: { send(data: string): void } | undefined;
  const emit = (dir: string, kind: string, msg: Record<string, unknown>) =>
    socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: record(dir, kind, msg) }));
  const changed = () =>
    socket?.send(
      JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/session_changed",
        params: { sessionId: SESSION, session: summary(), kind: "queue", seq: events.length },
      }),
    );

  /// How a new turn streams: the model's wait before its first token, its chunks and their cadence, a
  /// paragraph break every `paragraph` chunks (0: one line), and a tool call after `tool` chunks.
  type Shape = { wait: number; chunks: number; every?: number; paragraph?: number; tool?: number };
  /// A new turn comes into the chat at rest: its prompt, the stream `shape` describes, and its end.
  async function turn(id: string, shape: Shape) {
    status = "running";
    emit("mux", "user_message", { text: `New question ${id}`, promptId: id });
    emit("mux", "turn_started", {});
    changed();
    // fixed-wait: the model's wait before its first token is the input under test.
    if (shape.wait > 0) await Bun.sleep(shape.wait);
    for (let index = 0; index < shape.chunks; index++) {
      if (shape.tool === index) {
        const toolCallId = `${id}-tool`;
        emit(
          "in",
          "tool_call",
          update({
            sessionUpdate: "tool_call",
            toolCallId,
            kind: "execute",
            title: "bun test",
            status: "in_progress",
            rawInput: { command: "bun test" },
            _meta: { claude: { tool: "Bash" } },
          }),
        );
        // fixed-wait: the tool's run time is the input under test.
        await Bun.sleep(400);
        emit("in", "tool_call_update", update({ sessionUpdate: "tool_call_update", toolCallId, status: "completed" }));
      }
      const breaks = shape.paragraph && (index + 1) % shape.paragraph === 0;
      emit(
        "in",
        "agent_message_chunk",
        chunk(`Reply ${id} part ${index} with a few more words${breaks ? ".\n\n" : " "}`),
      );
      // fixed-wait: the stream's own cadence.
      await Bun.sleep(shape.every ?? 30);
    }
    emit("mux", "turn_result", { status: "completed" });
    status = "idle";
    changed();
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
          const message = JSON.parse(String(raw)) as { id?: number; method: string };
          if (message.method === "_acpmux/attach") socket = ws;
          if (message.id !== undefined)
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method) }));
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: null },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  const painted = (page: Page, count: number) =>
    page.evaluate(async (count) => {
      for (let frame = 0; frame < count; frame++) await window.cmuxPaintFrame();
    }, count);
  /// The view at rest: offset held and nothing finite animating for 12 painted frames.
  const rest = (page: Page) =>
    page.evaluate(async () => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const moving = () =>
        scroller
          .getAnimations({ subtree: true })
          .some(
            (animation) =>
              animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
          );
      let last = NaN;
      for (let held = 0, frames = 0; held < 12 && frames < 600; frames += 1) {
        await window.cmuxPaintFrame();
        const still = scroller.scrollTop === last && !moving();
        held = still ? held + 1 : 0;
        last = scroller.scrollTop;
      }
    });

  async function open(name: string) {
    const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
    await installPaintedFrames(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}`);
    await page.getByText("History 3.4").first().waitFor();
    await page.evaluate(() => document.fonts.ready);
    await painted(page, 2);
    await rest(page);
    return page;
  }

  /// One painted frame: each visible row's drawn top by id, the composer's top, the last row's foot.
  type Frame = { t: number; rows: Record<string, number>; composer?: number; foot?: number; top: number };
  /// Samples every painted frame right before paint (a ResizeObserver on a probe resized each frame,
  /// as agent-pane-stream-jitter.test.ts `sample`).
  const sample = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __frames: Frame[]; __stop: () => void };
      w.__frames = [];
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const probe = document.createElement("div");
      probe.style.cssText = "position:fixed;left:0;top:0;height:1px;width:1px;pointer-events:none;visibility:hidden";
      document.body.append(probe);
      let wide = false;
      const read = (now: number) => {
        const view = scroller.getBoundingClientRect();
        const composer = document.querySelector<HTMLElement>(".acpmux-dock")?.getBoundingClientRect().top;
        const rows: Record<string, number> = {};
        let foot: number | undefined;
        for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-row")) {
          const box = row.getBoundingClientRect();
          if (box.height <= 0) continue;
          foot = Math.max(foot ?? -Infinity, box.bottom);
          // Only what the reader sees above the composer.
          const floor = composer ?? view.bottom;
          if (box.bottom <= view.top || box.top >= floor) continue;
          const id = row.dataset.rowId ?? row.getAttribute("aria-posinset") ?? "";
          if (id) rows[id] = box.top;
        }
        w.__frames.push({ t: Math.round(now), rows, composer, foot, top: scroller.scrollTop });
      };
      const observer = new ResizeObserver(() => read(performance.now()));
      observer.observe(probe);
      const stopFrames = window.cmuxAfterPaint(
        () => {},
        () => {
          wide = !wide;
          probe.style.width = wide ? "2px" : "1px";
        },
      );
      w.__stop = () => {
        stopFrames();
        observer.disconnect();
        probe.remove();
      };
    });
  const stop = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __frames: Frame[]; __stop: () => void };
      w.__stop();
      return w.__frames;
    });
  /// Frames where a row seen in the frame before was drawn lower (rows only rise at the bottom).
  const drops = (frames: Frame[]) =>
    frames.flatMap((frame, index) => {
      const before = frames[index - 1];
      if (!before) return [];
      const moved = Object.entries(frame.rows).flatMap(([id, top]) => {
        const was = before.rows[id];
        return was !== undefined && top - was > 1 ? [`${id} ${was.toFixed(1)}->${top.toFixed(1)}`] : [];
      });
      return moved.length ? [`${frame.t}ms: ${moved.slice(0, 3).join(", ")}`] : [];
    });
  /// The blank between the last row's foot and the composer's top, at rest.
  const gap = (page: Page) =>
    page.evaluate(() => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const composer = document.querySelector<HTMLElement>(".acpmux-dock")!.getBoundingClientRect().top;
      let foot = -Infinity;
      for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-row")) {
        const box = row.getBoundingClientRect();
        if (box.height > 0) foot = Math.max(foot, box.bottom);
      }
      return Math.round(composer - foot);
    });

  const scenarios: (Shape & { label: string })[] = [
    { label: "a short reply", wait: 0, chunks: 6 },
    { label: "a reply after a wait on the model", wait: 700, chunks: 6 },
    { label: "a one-line reply", wait: 0, chunks: 1 },
    // A reply that grows the last row for seconds while the chat follows it.
    { label: "a long reply in paragraphs", wait: 300, chunks: 48, every: 60, paragraph: 4 },
    { label: "a reply with a tool call", wait: 300, chunks: 24, every: 60, paragraph: 3, tool: 8 },
  ];
  let count = 0;
  test.each(engines.flatMap(([name]) => scenarios.map((scenario) => [name, scenario] as const)))(
    "%s: at the bottom, a new turn with %p moves no row down",
    async (name, scenario) => {
      const page = await open(name);
      const before = await gap(page);
      await sample(page);
      const id = `n-${(count += 1)}`;
      await turn(id, scenario);
      await page.locator(".acpmux-row--last-footer").last().waitFor();
      // Past the held-room release (HELD_ROOM_QUIET_MS) and its glide.
      await painted(page, 90);
      await rest(page);
      const frames = await stop(page);
      const after = await gap(page);
      const dump = process.env.CMUX_BOTTOM_ARRIVAL_DUMP;
      if (dump === "-")
        console.log(
          `bottom-arrival ${name} ${scenario.label}: gap ${before}->${after}, ${frames.length} frames, drops ${JSON.stringify(drops(frames))}\n` +
            frames
              .map(
                (frame) =>
                  `  ${frame.t} top=${frame.top.toFixed(1)} foot=${frame.foot?.toFixed(1)} composer=${frame.composer?.toFixed(1)} rows=${Object.keys(frame.rows).length}`,
              )
              .join("\n"),
        );
      else if (dump) writeFileSync(`${dump}-${name}-${id}.json`, JSON.stringify({ scenario, before, after, frames }));
      await page.close();
      expect({ drops: drops(frames), gap: after }).toEqual({ drops: [], gap: before });
    },
  );
});
