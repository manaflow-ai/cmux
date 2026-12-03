// l10n-allow-file: test fixture prompts, not shipped UI.
// Older turns draw in place (Leo 2026-10-31: "WE DON'T NEED A FADE IN ANIMATION UNLESS IT'S THE WORST
// CASE" / "JUST BE MORE OPTIMISTIC"): pages of older history are asked for well ahead of the reader, so
// scrolling up meets rows already there, with no fade. Only a page that comes late, landing while the
// reader is already at the top of the loaded rows and at rest, fades in, each row once (cx-2lv1k). A page that
// lands while the reader still scrolls draws in full ink, with no 0.35 start (transcript motion model step 3,
// cmuxterm-hq docs/design/transcript-motion-model.md: "no 0.35 fade for rows mounted while scrolling"). The rows the chat
// opened with, rows already seen, and live rows (which keep their own entrance) never take that fade, and
// Reduce Motion draws older rows in full ink at once.
//
// Real Chromium from Playwright; skipped where it is not installed (the hosted webviews job).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-older-rows-fade.test.ts", async () => {
  setDefaultTimeout(240_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-older-rows-fade: skipping (run `bunx playwright install chromium`)");
    describe.skip("older rows fade", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const CHAT = "0190a000-0000-7000-8000-00000000f4de";
  const START = Date.UTC(2026, 9, 1, 9, 0, 0);
  const TURNS = 160;
  const update = (update: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update },
  });
  const chunk = (text: string) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
  type Event = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
  const events: Event[] = [];
  const record = (dir: string, kind: string, msg: Record<string, unknown>): Event => {
    const event = { sessionId: CHAT, seq: events.length + 1, at: START + events.length * 1000, dir, kind, msg };
    events.push(event);
    return event;
  };
  for (let n = 1; n <= TURNS; n++) {
    record("mux", "user_message", { text: `Question ${n}` });
    record("mux", "turn_started", {});
    record("in", "agent_message_chunk", chunk(`Answer ${n}: the build on this branch passes, `));
    record("in", "agent_message_chunk", chunk("and the checks on the merged head are green."));
    record("mux", "turn_result", { status: "completed" });
  }
  const lastSeq = events.length;
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/cmux",
    title: "Long chat",
    harness: "claude",
    family: "claude",
    status: "ready",
    turnCount: TURNS,
    updatedAt: START,
    lastSeq,
  };

  /// acpmux's paging: the newest `limit` records before `beforeSeq`, or the first `limit` after `afterSeq`.
  function page(params: Record<string, any>) {
    const limit = Math.min(Number(params.limit ?? 2000), 150);
    const held = events.slice(0, lastSeq);
    if (typeof params.afterSeq === "number" && params.beforeSeq === undefined) {
      const after = held.filter((event) => event.seq > params.afterSeq);
      return { events: after.slice(0, limit), hasMore: after.length > limit, lastSeq };
    }
    const before = held.filter((event) => event.seq < (params.beforeSeq ?? Infinity));
    return { events: before.slice(Math.max(0, before.length - limit)), hasMore: before.length > limit, lastSeq };
  }
  /// The oldest turn whose prompt the chat opened with: every turn from it on is a first-open row.
  let openedFrom = Infinity;
  function answer(method: string, params: Record<string, any>): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach": {
        const result = page(params);
        for (const event of result.events)
          if (event.kind === "user_message")
            openedFrom = Math.min(openedFrom, Number(String(event.msg.text).replace("Question ", "")));
        return { session, ...result };
      }
      case "_acpmux/events":
        return page(params);
      default:
        return null;
    }
  }

  let inflight = 0;
  /// How long the daemon takes to answer a page of older history: slow, the reader reaches the top first.
  let eventsDelay = 40;
  const sockets = new Set<{ send(data: string): void }>();
  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        open(ws) {
          sockets.add(ws);
        },
        close(ws) {
          sockets.delete(ws);
        },
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
          if (message.id === undefined) return;
          const result = answer(message.method, message.params ?? {});
          inflight++;
          setTimeout(
            () => {
              ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
              inflight--;
            },
            message.method === "_acpmux/events" ? eventsDelay : 40,
          );
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  type Fade = { id: string; text: string };
  /// Opens the chat with every row-level animation start recorded: the row, its text, its animation.
  async function open(reducedMotion: "reduce" | "no-preference"): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 }, reducedMotion });
    await installPaintedFrames(page);
    await page.addInitScript(() => {
      const fades: { id: string; text: string; name: string }[] = [];
      (window as unknown as { __rowAnimations: typeof fades }).__rowAnimations = fades;
      document.addEventListener(
        "animationstart",
        (event) => {
          const row = event.target as HTMLElement;
          if (!row.classList?.contains("acpmux-row")) return;
          // A message's age ("3 weeks ago", #23769) runs straight on from its text, so "Question 130"
          // would read as turn 1303: the row's text without it.
          const words = row.cloneNode(true) as HTMLElement;
          for (const time of words.querySelectorAll("time")) time.remove();
          fades.push({ id: row.dataset.rowId ?? "", text: words.textContent ?? "", name: event.animationName });
        },
        true,
      );
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${CHAT}`);
    await page.getByText(`Question ${TURNS}`, { exact: true }).waitFor({ timeout: 60_000 });
    await settle(page);
    await animationsDone(page);
    const box = (await page.locator(".acpmux-scroll").boundingBox())!;
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    return page;
  }
  /// The older-history fades so far: row-level animations other than a live row's entrance.
  const olderFades = async (page: Page): Promise<Fade[]> =>
    (
      await page.evaluate(
        () => (window as unknown as { __rowAnimations: { id: string; text: string; name: string }[] }).__rowAnimations,
      )
    )
      .filter(
        (animation) =>
          animation.name !== "cv-enter" &&
          animation.name !== "cv-enter-fade" &&
          animation.name !== "cv-fresh-ink" &&
          animation.name !== "cv-message-enter",
      )
      .map(({ id, text }) => ({ id, text }));
  /// The turn a row belongs to, from its prompt or its answer (a "Worked for" footer has none).
  const turnOf = (text: string) => {
    const match = /(?:Question|Answer) (\d+)/.exec(text);
    return match ? Number(match[1]) : undefined;
  };
  /// Until the daemon has answered every request and the transcript has held its scroll position
  /// over three painted frames.
  const settle = async (page: Page) => {
    for (let tries = 0; tries < 50; tries++) {
      await page.evaluate(
        () =>
          new Promise<void>((resolve) => {
            let last = -1;
            let still = 0;
            window.cmuxAfterPaint(() => {
              const top = document.querySelector<HTMLElement>(".acpmux-scroll")!.scrollTop;
              still = top === last ? still + 1 : 0;
              last = top;
              if (still < 2) return true;
              resolve();
              return false;
            });
          }),
      );
      if (inflight === 0) return;
    }
  };
  /// Until every row animation running has finished (an older row's fade, a live row's entrance)
  /// and two more frames have painted with none started.
  const animationsDone = async (page: Page) => {
    for (let tries = 0; tries < 20; tries++) {
      const running = await page.evaluate(async () => {
        const finite = () =>
          document.getAnimations().filter((animation) => animation.effect?.getComputedTiming().endTime !== Infinity);
        await Promise.all(finite().map((animation) => animation.finished.catch(() => undefined)));
        await window.cmuxPaintFrame();
        await window.cmuxPaintFrame();
        return finite().filter((animation) => animation.playState === "running").length;
      });
      if (running === 0) return;
    }
  };
  /// Wheels up until a prompt older than `turn` is in view.
  async function scrollUpTo(page: Page, turn: number) {
    for (let step = 0; step < 300; step++) {
      const seen = await page.evaluate((turn) => {
        const view = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
        return [...document.querySelectorAll<HTMLElement>(".cv-user__bubble")].some((bubble) => {
          const box = bubble.getBoundingClientRect();
          const n = Number((bubble.textContent ?? "").replace("Question ", ""));
          return n < turn && box.bottom > view.top && box.top < view.bottom;
        });
      }, turn);
      if (seen) return;
      await page.mouse.wheel(0, -300);
      await settle(page);
    }
    throw new Error(`never scrolled to a turn before ${turn}`);
  }

  test("rows of an older page loaded ahead draw in place; opened and live rows do not fade", async () => {
    const page = await open("no-preference");
    const errors: string[] = [];
    page.on("pageerror", (error) => errors.push(error.message));
    expect(openedFrom).toBeLessThan(TURNS);
    // Opening draws its rows in full ink: nothing fades.
    expect(await olderFades(page)).toEqual([]);

    // Up through the rows the chat opened with and well into the older pages: each page was asked for
    // ahead of the reader and landed before the reader got there, so none of its rows fades.
    const target = openedFrom - 20;
    await scrollUpTo(page, target);
    await animationsDone(page);
    expect(await olderFades(page)).toEqual([]);
    const settled = await page.evaluate(() => {
      const view = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
      return [...document.querySelectorAll<HTMLElement>(".acpmux-row")]
        .filter((row) => {
          const box = row.getBoundingClientRect();
          return box.bottom > view.top + 40 && box.top < view.bottom;
        })
        .map((row) => getComputedStyle(row).opacity);
    });
    expect(new Set(settled)).toEqual(new Set(["1"]));

    // Down and back up over the same rows: still nothing fades.
    for (let step = 0; step < 6; step++) {
      await page.mouse.wheel(0, 300);
      await settle(page);
    }
    for (let step = 0; step < 6; step++) {
      await page.mouse.wheel(0, -300);
      await settle(page);
    }
    await animationsDone(page);
    expect(await olderFades(page)).toEqual([]);

    // Back at the latest message, a live turn arrives: it keeps its own entrance and never the older fade.
    await page.evaluate(() => {
      const node = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      node.scrollTop = node.scrollHeight;
    });
    await settle(page);
    await animationsDone(page);
    const send = (dir: string, kind: string, msg: Record<string, unknown>) => {
      const event = record(dir, kind, msg);
      for (const socket of sockets)
        socket.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
    };
    send("mux", "user_message", { text: "Question live" });
    send("mux", "turn_started", {});
    send("in", "agent_message_chunk", chunk("Live answer: the release compile is green."));
    send("mux", "turn_result", { status: "completed" });
    await page.getByText("Question live", { exact: true }).waitFor({ timeout: 10_000 });
    await animationsDone(page);
    expect(await olderFades(page)).toEqual([]);
    expect(errors).toEqual([]);
    await page.close();
  });

  test("a page that comes late, with the reader at the top, fades in once; opened rows do not", async () => {
    events.length = lastSeq;
    const page = await open("no-preference");
    const errors: string[] = [];
    page.on("pageerror", (error) => errors.push(error.message));
    expect(await olderFades(page)).toEqual([]);
    // The daemon is slow now: the reader reaches the top of the loaded rows before the next page lands.
    eventsDelay = 1500;
    try {
      await page.evaluate(() => {
        document.querySelector<HTMLElement>(".acpmux-scroll")!.scrollTop = 0;
      });
      await page.waitForFunction(
        () =>
          (window as unknown as { __rowAnimations: { name: string }[] }).__rowAnimations.some(
            (animation) => animation.name === "acpmux-older-in",
          ),
        undefined,
        { timeout: 20_000 },
      );
      await settle(page);
      await animationsDone(page);
    } finally {
      eventsDelay = 40;
    }
    const fades = await olderFades(page);
    const turns = fades.map((fade) => turnOf(fade.text)).filter((turn) => turn !== undefined);
    // Rows of the late page faded in, and only rows older than the ones the chat opened with.
    expect(turns.some((turn) => turn < openedFrom)).toBe(true);
    expect(turns.filter((turn) => turn >= openedFrom)).toEqual([]);
    // Each faded once, and settled to full ink.
    const ids = fades.map((fade) => fade.id);
    expect(ids.length - new Set(ids).size).toBe(0);
    const settled = await page.evaluate(() => {
      const view = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
      return [...document.querySelectorAll<HTMLElement>(".acpmux-row")]
        .filter((row) => {
          const box = row.getBoundingClientRect();
          return box.bottom > view.top + 40 && box.top < view.bottom;
        })
        .map((row) => getComputedStyle(row).opacity);
    });
    expect(new Set(settled)).toEqual(new Set(["1"]));
    expect(errors).toEqual([]);
    await page.close();
  });

  test("a page that comes late while the reader is still wheeling up draws in full ink, with no fade", async () => {
    events.length = lastSeq;
    const page = await open("no-preference");
    const errors: string[] = [];
    page.on("pageerror", (error) => errors.push(error.message));
    expect(await olderFades(page)).toEqual([]);
    // How long before each late row mounted the reader's last wheel was, and whether it took the fade class.
    await page.evaluate((openedFrom) => {
      const scope = window as unknown as {
        __lastWheel: number;
        __lateGaps: number[];
        __lateOlder: number;
        __keepWheeling: number;
      };
      scope.__lastWheel = -Infinity;
      scope.__lateGaps = [];
      scope.__lateOlder = 0;
      document.addEventListener("wheel", () => void (scope.__lastWheel = performance.now()), {
        capture: true,
        passive: true,
      });
      const seen = new WeakSet<Element>();
      const check = (node: Node) => {
        if (!(node instanceof HTMLElement)) return;
        for (const row of [node, ...node.querySelectorAll<HTMLElement>(".acpmux-row")]) {
          if (!row.classList.contains("acpmux-row") || seen.has(row)) continue;
          const turn = /(?:Question|Answer) (\d+)/.exec(row.textContent ?? "");
          if (!turn || Number(turn[1]) >= openedFrom) continue;
          seen.add(row);
          scope.__lateGaps.push(performance.now() - scope.__lastWheel);
          if (row.classList.contains("acpmux-row--older")) scope.__lateOlder += 1;
        }
      };
      new MutationObserver((records) => {
        for (const record of records) {
          check(record.target);
          for (const node of record.addedNodes) check(node);
        }
      }).observe(document.body, { subtree: true, childList: true, attributes: true, attributeFilter: ["class"] });
      // The page wheels on its own every 40ms too, so a loaded runner's slow round trips to the driver
      // (one was 295ms in CI) never let the reader settle between the driver's wheels.
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      scope.__keepWheeling = window.setInterval(
        () => scroller.dispatchEvent(new WheelEvent("wheel", { deltaY: -600, bubbles: true, cancelable: true })),
        40,
      );
    }, openedFrom);
    // The daemon is slow: the reader wheels up to the top of the loaded rows and keeps wheeling there
    // (every 40ms, well inside the 250ms a scroll takes to settle) while the next page lands.
    eventsDelay = 1500;
    let landed = false;
    try {
      const until = Date.now() + 20_000;
      while (!landed && Date.now() < until) {
        await page.mouse.wheel(0, -600);
        // fixed-wait: the timing is the behaviour under test: a reader who keeps wheeling, one wheel every
        // 40ms, inside the 250ms a scroll takes to settle, so the late page lands while the reader moves.
        await page.waitForTimeout(40);
        landed = await page.evaluate(() => (window as unknown as { __lateGaps: number[] }).__lateGaps.length > 0);
      }
      await page.evaluate(() => clearInterval((window as unknown as { __keepWheeling: number }).__keepWheeling));
      await settle(page);
      await animationsDone(page);
    } finally {
      eventsDelay = 40;
    }
    // The late page's rows mounted while the reader was moving, and none took the older fade.
    expect(landed).toBe(true);
    const late = await page.evaluate(() => {
      const scope = window as unknown as { __lateGaps: number[]; __lateOlder: number };
      return { gaps: scope.__lateGaps, older: scope.__lateOlder };
    });
    expect(Math.min(...late.gaps)).toBeLessThan(250);
    expect(late.older).toBe(0);
    expect(await olderFades(page)).toEqual([]);
    expect(errors).toEqual([]);
    await page.close();
  });

  test("Reduce Motion draws rows of an older page in full ink at once", async () => {
    events.length = lastSeq;
    const page = await open("reduce");
    const errors: string[] = [];
    page.on("pageerror", (error) => errors.push(error.message));
    await scrollUpTo(page, openedFrom - 20);
    // No frame of a fade: every older row in view is already in full ink, with no animation on it.
    const rows = await page.evaluate(() => {
      const view = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
      return [...document.querySelectorAll<HTMLElement>(".acpmux-row")]
        .filter((row) => {
          const box = row.getBoundingClientRect();
          return box.bottom > view.top && box.top < view.bottom;
        })
        .map((row) => ({
          opacity: getComputedStyle(row).opacity,
          animations: row.getAnimations().length,
        }));
    });
    expect(rows.length).toBeGreaterThan(0);
    expect(rows.filter((row) => row.opacity !== "1" || row.animations > 0)).toEqual([]);
    expect(await olderFades(page)).toEqual([]);
    expect(errors).toEqual([]);
    await page.close();
  });
});
