// cmux-web-test-timeout: 900
// The composer's change moves the layout as one motion (Leo, 2026-12-12: "adding and removing attachments
// need to get the memo that the layout moves as one, not multiple motions. get the motion working as a
// unit, and look for how we can fix these entire classes of bugs"). In his recording the latest turn was a
// short reply, so the transcript kept empty room under it (the sent turn owns a view of height): each new
// line raised the rows with the composer, and then the room took the growth and the rows glided back down,
// two motions for one key. The same for an attachment placed and removed.
//
// On every painted frame this reads the composer box's top and edges, its controls row, and each row on
// screen by its id, and judges them with src/layout/oneMotion.ts: no box may turn back or stop and start
// again within one change (`split` 0). Each list that can draw the chat: TanStack (the default), the
// anchored list and the shipped VirtualTranscript.
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { judgeOneMotion } from "../src/layout/oneMotion";
import { installRenderedFrames } from "./support/renderedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("composer-moves-as-one-browser.test.ts", async () => {
  setDefaultTimeout(540_000);
  const engines = Object.entries({ chromium, webkit });
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const SESSION = "0190a000-0000-7000-8000-0000000000d8";
  const summary = () => ({
    sessionId: SESSION,
    cwd: "/home/dev/sun",
    title: "Dock",
    harness: "claude",
    family: "claude",
    status: "idle",
    steering: true,
    queuePaused: false,
    queued: 0,
    queue: [],
    turnCount: 1,
    updatedAt: Date.now(),
  });
  type Event = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
  let events: Event[] = [];
  const record = (dir: string, kind: string, msg: Record<string, unknown>) => {
    const event = { sessionId: SESSION, seq: events.length + 1, at: Date.now(), dir, kind, msg };
    events.push(event);
    return event;
  };
  let opened = 0;
  const history = () => {
    events = [];
    record("mux", "user_message", { text: "Fill the view", promptId: "p-0" });
    record("mux", "turn_started", {});
    for (let index = 0; index < 14; index++)
      record("in", "agent_message_chunk", {
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: `History paragraph ${index}. Words that fill the view.\n\n` },
          },
        },
      });
    record("mux", "turn_result", { status: "completed" });
    opened = events.length;
  };
  history();
  let socket: { send(data: string): void } | undefined;
  function answer(method: string, params: Record<string, unknown> | undefined): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach":
        return { session: summary(), lastSeq: opened, events: events.slice(0, opened) };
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
  const pasteImage = (page: Page) =>
    page.evaluate(async () => {
      const canvas = document.createElement("canvas");
      canvas.width = 640;
      canvas.height = 400;
      const context = canvas.getContext("2d")!;
      context.fillStyle = "#3a6";
      context.fillRect(0, 0, 640, 400);
      const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
      const data = new DataTransfer();
      data.items.add(new File([blob], "shot.png", { type: "image/png" }));
      const paste = new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true });
      if (paste.clipboardData !== data) Object.defineProperty(paste, "clipboardData", { value: data });
      document.querySelector(".acpmux-composer-box .ProseMirror")!.dispatchEvent(paste);
    });

  /// Opens the chat on `list` and sends a short question that gets a short reply, so the transcript keeps
  /// empty room under the latest turn (his recording), and leaves the field focused.
  const openUnderShortReply = async (page: Page, hash: string | undefined) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}${hash ? `&${hash}` : ""}`,
    );
    await page.getByText("History paragraph 13.").waitFor();
    // fixed-wait: the opened chat settles.
    await page.waitForTimeout(600);
    const field = page.locator(".acpmux-composer-box .ProseMirror").first();
    await field.click();
    await page.keyboard.type("Short question", { delay: 5 });
    await page.keyboard.press("Enter");
    await page.locator(".cv-user__bubble", { hasText: "Short question" }).first().waitFor({ timeout: 30_000 });
    for (const [kind, msg] of [
      ["turn_started", {}],
      [
        "agent_message_chunk",
        {
          method: "session/update",
          params: {
            sessionId: "agent-1",
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Short answer." } },
          },
        },
      ],
      ["turn_result", { status: "completed" }],
    ] as [string, Record<string, unknown>][]) {
      const event = record(kind === "agent_message_chunk" ? "in" : "mux", kind, msg);
      socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
    }
    await page.getByText("Short answer.").waitFor();
    // fixed-wait: the send's motion and the turn's end come to rest.
    await page.waitForTimeout(1500);
    await page.locator(".acpmux-composer-box .ProseMirror").first().click();
  };

  const LISTS = { tanstack: undefined, anchored: "tanstackVirtual=0", shipped: "anchoredList=0" } as const;
  for (const [name] of engines)
    for (const [list, hash] of Object.entries(LISTS))
      test(`${name}, ${list} list: under a short reply, lines and an attachment each move the layout as one`, async () => {
        history();
        const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
        await installRenderedFrames(page);
        // dbg: MOVES_AS_ONE_WATCH=0 runs the page without the dev layout watch (conversation/layoutWatch.ts).
        if (process.env.MOVES_AS_ONE_WATCH === "0")
          await page.addInitScript(() => localStorage.setItem("cmux.layoutWatch", "0"));
        await openUnderShortReply(page, hash);
        const results: Awaited<ReturnType<typeof judge>>[] = [];
        // Lines typed, then taken back, at a person's pace: each line its own change.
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
        results.push(await judge(page, `${name}/${list}/lines`));
        // An attachment placed, then removed with its ×.
        await probe(page);
        await pasteImage(page);
        await page.waitForFunction(
          () => {
            const image = document.querySelector<HTMLImageElement>(".acpmux-composer-box [data-inline-attachment] img");
            return !!image && image.complete && image.naturalWidth > 0;
          },
          undefined,
          { timeout: 30_000 },
        );
        // fixed-wait: the placement's motion comes to rest.
        await page.waitForTimeout(700);
        const chip = page.locator(".acpmux-composer-box [data-inline-attachment]").first();
        await chip.hover();
        await chip.locator(".acpmux-attachment-remove").click();
        await page.waitForFunction(
          () => !document.querySelector(".acpmux-composer-box [data-inline-attachment]"),
          undefined,
          { timeout: 10_000 },
        );
        // fixed-wait: the removal's motion comes to rest.
        await page.waitForTimeout(700);
        results.push(await judge(page, `${name}/${list}/attachment`));
        await page.close();
        for (const result of results) {
          expect(result.frames).toBeGreaterThan(20);
          expect(result.splits).toEqual([]);
          if (list === "shipped") expect(result.chase).toBeLessThan(0.5);
        }
      });
  // A cold worker's busy main thread: the pasted image's header answers after the paste's frame
  // (attachmentIntakeModel.ts SHAPE_WAIT_MS), so its tile first shows before its shape is known and
  // takes the shape later. The first run on a fresh pool worker did this: the composer rose 71.5 px,
  // stopped, and rose 29.7 px more. Here the header read is held 120 ms, so it always answers late.
  for (const [name] of engines)
    test(`${name}: an image whose header answers after the paste's frame still moves the layout as one`, async () => {
      history();
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
      await installRenderedFrames(page);
      await page.addInitScript(() => {
        // dbg: each height animation the field starts, for a split's account.
        const log: unknown[] = ((window as unknown as { __anims: unknown[] }).__anims = []);
        const animate = Element.prototype.animate;
        Element.prototype.animate = function (this: Element, frames, options) {
          const animation = animate.call(this, frames, options);
          const list = Array.isArray(frames) ? (frames as Keyframe[]) : [];
          const entry = {
            at: Math.round(performance.now() * 10) / 10,
            timeline: document.timeline.currentTime,
            cls: String((this as HTMLElement).className).split(" ")[0],
            from: list[0]?.height,
            to: list[list.length - 1]?.height,
            duration: typeof options === "object" ? options.duration : options,
            cancelledAt: undefined as number | undefined,
          };
          log.push(entry);
          animation.addEventListener("cancel", () => (entry.cancelledAt = Math.round(performance.now() * 10) / 10));
          return animation;
        };
        const read = Blob.prototype.arrayBuffer;
        Blob.prototype.arrayBuffer = function (this: Blob) {
          const bytes = read.call(this);
          // imageWork.ts imageSize reads a header's first 64 bytes.
          return (window as unknown as { __lateHeader?: boolean }).__lateHeader && this.size <= 64
            ? new Promise<ArrayBuffer>((resolve) => setTimeout(() => resolve(bytes), 120))
            : bytes;
        };
      });
      await openUnderShortReply(page, undefined);
      await probe(page);
      await page.evaluate(() => ((window as unknown as { __lateHeader?: boolean }).__lateHeader = true));
      await pasteImage(page);
      // The tile's own renders while the field moves (its header answering, its picture arriving) each
      // tell the field its shape again (fieldGrowthEvent.ts TILE_SHAPE_EVENT) with the same end: here on
      // every frame of the move, so a call that costs the move a frame shows on every run, not one in two.
      await page.evaluate(
        () =>
          new Promise<void>((resolve) => {
            let frames = 0;
            const tell = () => {
              const tile = document.querySelector(".acpmux-composer-box [data-inline-attachment]");
              if (tile && !tile.querySelector("[data-sizing]"))
                tile.dispatchEvent(new CustomEvent("acpmux-tile-shape", { bubbles: true }));
              if ((frames += 1) < 20) requestAnimationFrame(tell);
              else resolve();
            };
            requestAnimationFrame(tell);
          }),
      );
      await page.waitForFunction(
        () => {
          const image = document.querySelector<HTMLImageElement>(".acpmux-composer-box [data-inline-attachment] img");
          return !!image && image.complete && image.naturalWidth > 0;
        },
        undefined,
        { timeout: 30_000 },
      );
      // fixed-wait: the placement's motion comes to rest.
      await page.waitForTimeout(700);
      const result = await judge(page, `${name}/tanstack/late-header`);
      console.log(
        `MOVES_AS_ONE_ANIMS ${JSON.stringify(await page.evaluate(() => (window as unknown as { __anims: unknown[] }).__anims))}`,
      );
      await page.close();
      expect(result.frames).toBeGreaterThan(20);
      expect(result.splits).toEqual([]);
    });
});
