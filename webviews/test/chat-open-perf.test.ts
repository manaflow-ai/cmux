// l10n-allow-file: test fixture prompts, replies and mode names, not shipped UI.
// cmux-web-test-timeout: 540
//
// Leo, 2026-10-20: "do chats load fast yet? even with a high number of chats and high load? does it
// still flash or flicker? It should have no layout shift, then a fast fade-in, and be instant if
// cached." This opens chats in the agent pane against a stand-in acpmux that answers like a busy
// daemon (every call slow, attach slower), with 120 chats listed, and holds the pane to:
//
//   - a chat opened again (tail in the page) draws in CACHED_PAINT_MS;
//   - a chat opened first time draws in COLD_PAINT_MS;
//   - after the draw, no drawn row moves and no frame leaves part of the transcript's view empty.
//
// Two phases: daemon quiet, then BUSY_LANES chats working, each reporting changes (the "high load"
// half). A cold open holds the last snapshot for up to SWITCH_HOLD_MS (1500 ms, direct.ts) and
// changes arriving under that hold are drawn nowhere, so the cold draw is the one part the load
// does not redraw. A cached open releases the hold on its draw, and both phases then watch
// SETTLE_MS unheld, where the load really redraws. So "instant if cached" is measured under load.
// Under load the millisecond budgets get the dev bundle's render frame as slack; frame counts and
// the no-shift, no-blank rules stay the same.
//
// The sampler reads each row's place every frame after the draw, so a row placed by an estimate
// and then by its drawn height (the flicker Leo saw) counts as a shift.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("chat-open-perf.test.ts", async () => {
  setDefaultTimeout(240_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("chat-open-perf: skipping (run `bunx playwright install chromium`)");
    describe.skip("chat open perf", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const START = Date.UTC(2026, 9, 20, 9, 0, 0);
  /// Chats in the list, like a long history (Leo: "a high number of chats").
  const CHAT_COUNT = 120;
  /// Chats one run opens, each cold then again from the page's cache.
  const VISITS = 6;
  /// A busy daemon's round trip, and the extra cost of attaching a chat with a tail.
  const CALL_MS = 20;
  const ATTACH_MS = 150;
  /// Chats working while the reader opens others (Leo: "high load"), each reporting changes. This
  /// is how many chats the changes rotate over, not the rate; ``BUSY_TICK_MS`` sets the rate.
  const BUSY_LANES = 40;
  /// One lane reports per tick, round robin: twenty changes a second. Each is stamped newer than
  /// every chat, so busy lanes keep re-sorting to the top: the hardest case, a list reordering
  /// under the reader.
  const BUSY_TICK_MS = 50;
  /// The brief's budgets: a chat the page already read draws inside 100 ms, a first read inside
  /// 400 ms (attach round trip plus row layout).
  const CACHED_PAINT_MS = 100;
  const COLD_PAINT_MS = 400;
  /// The Vite dev server's pane (unminified React, React Compiler dev output) spends 70-110 ms on
  /// the one frame that renders a chat; the log's `frames to the draw` shows a cached open is that
  /// single frame. So budgets are the brief's plus that frame; the frame count pins the round trips.
  const DEV_RENDER_MS = 200;
  /// Frames a cached open may take to draw. This, not the millisecond budget, separates cached from
  /// cold (ten-plus frames); the slack tolerates a loaded runner but not an acpmux round trip.
  const CACHED_DRAW_FRAMES = 3;
  /// Longest fade for a cold-read chat (Leo, 2026-10-21: "a fast fade in"), and where its end may
  /// land: one frame late at most, by the longest frame spanned or FADE_FRAME_SLACK_MS, whichever is
  /// more. The fade's own length is held exactly, from its animation.
  const FADE_MS = 150;
  const FADE_FRAME_SLACK_MS = 50;
  /// How long after the draw the sampler watches for shifts and blank frames.
  const SETTLE_MS = 700;
  /// Cost of the permission-group and handoff reads in the side-reads run: longer than the attach,
  /// as on a daemon with a busy permission store (HQ#5914, finding 3). Other runs answer in CALL_MS.
  const SIDE_READ_MS = 400;
  /// `CMUX_CHAT_OPEN_PERF_VIDEO=<dir>` records the run for a PR before/after.
  const videoDir = process.env.CMUX_CHAT_OPEN_PERF_VIDEO;

  const modes = (current: string) => ({
    currentModeId: current,
    availableModes: [
      { id: "default", name: "Manual", description: "Always ask before making changes" },
      { id: "acceptEdits", name: "Accept edits", description: "Edit files without asking" },
      { id: "bypassPermissions", name: "Bypass permissions", description: "Accepts all permissions" },
    ],
  });

  /// One chat's summary and attach page: a tail of prompts, replies and a tool run, ending in a
  /// line only this chat carries (`marker`).
  const chat = (index: number) => {
    const sessionId = `0190a000-0000-7000-8000-${String(index).padStart(12, "0")}`;
    const marker = `Chat ${index} tail reached.`;
    const listed = {
      sessionId,
      cwd: `/home/dev/project-${index % 7}`,
      title: `Chat ${index}: uploader retry path`,
      harness: "claude",
      family: "claude",
      model: "claude-sonnet",
      status: "idle",
      turnCount: 4,
      updatedAt: START - index * 60_000,
      currentModeId: index % 3 === 0 ? "bypassPermissions" : "default",
    };
    const steps: [string, string, Record<string, unknown>][] = [];
    const say = (text: string) =>
      steps.push([
        "in",
        "agent_message_chunk",
        {
          method: "session/update",
          params: {
            sessionId,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
          },
        },
      ]);
    for (let turn = 0; turn < 4; turn += 1) {
      steps.push(["mux", "user_message", { text: `Turn ${turn}: look at the retry path in uploader.ts` }]);
      steps.push(["mux", "turn_started", {}]);
      say(
        `Reading \`uploader.ts\` for turn ${turn}.\n\n` +
          "The retry loop gives up after the first failure, so a flaky upload never gets a second\n" +
          "chance. The fix keeps the backoff the config already names.\n\n" +
          "- read the config\n- wrap the send\n- cover it with a test\n",
      );
      say(
        "```ts\n" +
          `const retries = config.retries ?? ${turn + 2};\n` +
          "for (let attempt = 0; attempt < retries; attempt += 1) {\n" +
          "  const sent = await send(part);\n" +
          "  if (sent.ok) return sent;\n" +
          "}\n```\n",
      );
      if (turn === 3) say(marker);
      steps.push(["mux", "turn_result", { status: "completed" }]);
    }
    const events = steps.map(([dir, kind, msg], at) => ({
      sessionId,
      seq: at + 1,
      at: START + at * 1000,
      dir,
      kind,
      msg,
    }));
    return {
      sessionId,
      marker,
      title: listed.title,
      listed,
      attached: { ...listed, modes: modes(listed.currentModeId) },
      events,
    };
  };
  const chats = [...Array(CHAT_COUNT).keys()].map(chat);
  const byId = new Map(chats.map((entry) => [entry.sessionId, entry]));

  let attaches = 0;
  /// Chats whose `_acpmux/events` answers their page (hover test); empty otherwise.
  const readable = new Set<string>();
  /// When the newest page connected (`initialize`), and when each chat's attach was answered.
  let initializedAt = 0;
  const attachAnsweredAt = new Map<string, number>();
  /// The app host's tail store (AgentPaneTailCache.swift): in memory, 20 most recent chats, shared
  /// by all pages. The hover test's pages reach it through `cmuxHostTail`.
  const hostTails = new Map<string, unknown>();
  const hostWrites = new Map<string, () => void>();
  const hostTail = (method: string, params: { sessionId?: string; tail?: unknown }) => {
    const sessionId = String(params.sessionId ?? "");
    if (method === "chat.tail.get") return hostTails.get(sessionId) ?? null;
    // A hover's hand-over is kept only over an older tail, as AgentPaneTailCache.rememberIfNewer.
    const newest = (tail: unknown) =>
      Math.max(0, ...((tail as { events?: { seq: number }[] } | undefined)?.events ?? []).map((event) => event.seq));
    const kept = hostTails.get(sessionId);
    if ((params as { ifNewer?: boolean }).ifNewer === true && kept && newest(kept) >= newest(params.tail)) return null;
    hostTails.delete(sessionId);
    if (params.tail) hostTails.set(sessionId, params.tail);
    while (hostTails.size > 20) hostTails.delete(hostTails.keys().next().value!);
    if (params.tail) hostWrites.get(sessionId)?.();
    return null;
  };
  /// Chats one run opens: far apart in the list and below the recent chats the pane reads ahead
  /// (direct.ts READ_AHEAD_RECENT), so each first visit is cold (chat-switch-prefetch.test.ts holds
  /// the read-ahead).
  const picked = [...Array(VISITS).keys()].map((at) => chats[20 + at * 17]!);
  /// Chats working under load, none of them opened by the run: a reader's own chat redrawing is
  /// its attach, not the load.
  const busyLanes = chats.filter((entry) => !picked.includes(entry)).slice(-BUSY_LANES);
  /// The load is on (second phase); `pushed` counts changes sent.
  let busy = false;
  let pushed = 0;
  /// Side-reads run is on: permission and handoff reads take SIDE_READ_MS.
  let slowSideReads = false;
  const timers = new Map<unknown, ReturnType<typeof setInterval>>();
  const SIDE_OPERATIONS = [
    "_acpmux/permission_groups",
    "_acpmux/permission_group_respond",
    "_acpmux/permission_chat_revoke",
    "_acpmux/handoff_prepare",
    "_acpmux/handoff_get",
    "_acpmux/handoff_draft",
    "_acpmux/handoff_start",
    "_acpmux/handoff_discard",
  ];
  const sideRead = (method: string) => method === "_acpmux/permission_groups" || method === "_acpmux/handoff_get";
  function answer(method: string, params: Record<string, any>): unknown {
    switch (method) {
      case "initialize":
        // Permission group and handoff operations, so opens read them as the app does.
        return {
          protocolVersion: 1,
          _meta: { acpmux: { origin: "local", extensions: [], operations: SIDE_OPERATIONS } },
        };
      case "_acpmux/permission_groups":
        return {
          groups: [],
          chatAllowance: { active: false, expires: "session_stop_or_daemon_restart" },
          coverage: { label: "acp_requests_only", isolation: "unverified", detail: "ACP requests only" },
          batching: { windowMs: 50, maxItems: 8, maxPendingGroups: 4, maxReceipts: 8 },
        };
      case "_acpmux/handoff_get":
        return null;
      case "_acpmux/watch":
        return { sessions: chats.map((entry) => entry.listed) };
      case "_acpmux/attach": {
        attaches += 1;
        const entry = byId.get(String(params.sessionId))!;
        return { session: entry.attached, lastSeq: entry.events.length, events: entry.events };
      }
      case "_acpmux/events": {
        const entry = byId.get(String(params.sessionId));
        // Hover test's chats answer a read ahead with their page; others answer empty, so the recent
        // chats' read-ahead fills nothing in other tests.
        if (entry && readable.has(entry.sessionId))
          return { events: entry.events, hasMore: false, lastSeq: entry.events.length };
        return { events: [], hasMore: false, lastSeq: entry?.events.length ?? 0 };
      }
      default:
        return null;
    }
  }

  /// A chat whose attach outlasts the switch hold (SWITCH_HOLD_MS, 1500 ms since 42200fa63cc5) and
  /// whose agent says LIVE_MARKER at SLOW_LIVE_MS, after the hold gave up and before the attach
  /// lands at SLOW_ATTACH_MS. No run above opens it; it is not a busy lane.
  const slowChat = chats[3]!;
  const SLOW_LIVE_MS = 1_800;
  const SLOW_ATTACH_MS = 2_400;
  const LIVE_MARKER = "Live line before the read.";
  /// Attach time for the hover test's chats (`readable`). That test asks whether the page's draw or
  /// its attach answer came first, so the attach must outlast any draw from the host's copy: at
  /// ATTACH_MS (150 ms) the copy's draw (150-290 ms after `initialize` on a loaded runner) tied with
  /// it, and a hovered tab 130 ms ahead of its cold twin read "no". Only a page with no copy waits
  /// for it; its length is not measured.
  const HOVER_ATTACH_MS = 1_000;

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const url = (session: string) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    return `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${session}`;
  };
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        // While the socket is open and a run enabled them, lanes report one per tick, each with the
        // full summary a change carries, as acpmux sends it.
        open(ws) {
          const timer = setInterval(() => {
            if (!busy) return;
            const entry = busyLanes[pushed % busyLanes.length]!;
            pushed += 1;
            ws.send(
              JSON.stringify({
                jsonrpc: "2.0",
                method: "_acpmux/session_changed",
                params: {
                  kind: "updated",
                  session: {
                    ...entry.listed,
                    status: "running",
                    turnCount: entry.listed.turnCount + pushed,
                    updatedAt: START + pushed * BUSY_TICK_MS,
                  },
                },
              }),
            );
          }, BUSY_TICK_MS);
          timers.set(ws, timer);
        },
        close(ws) {
          const timer = timers.get(ws);
          if (timer !== undefined) clearInterval(timer);
          timers.delete(ws);
        },
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
          if (message.id === undefined) return;
          const result = answer(message.method, message.params ?? {});
          if (message.method === "initialize") initializedAt = Date.now();
          const slow = message.method === "_acpmux/attach" && message.params?.sessionId === slowChat.sessionId;
          // The slow chat's agent speaks while its attach is out, after the hold gave up: a live row drawn
          // before the chat was read.
          if (slow)
            setTimeout(
              () =>
                ws.send(
                  JSON.stringify({
                    jsonrpc: "2.0",
                    method: "_acpmux/event",
                    params: {
                      sessionId: slowChat.sessionId,
                      seq: slowChat.events.length + 1,
                      at: START + 3_600_000,
                      dir: "in",
                      kind: "agent_message_chunk",
                      msg: {
                        method: "session/update",
                        params: {
                          sessionId: slowChat.sessionId,
                          update: {
                            sessionUpdate: "agent_message_chunk",
                            content: { type: "text", text: LIVE_MARKER },
                          },
                        },
                      },
                    },
                  }),
                ),
              SLOW_LIVE_MS,
            );
          // Every call costs a round trip, an attach more: the daemon is busy.
          setTimeout(
            () => {
              if (message.method === "_acpmux/attach")
                attachAnsweredAt.set(String(message.params?.sessionId), Date.now());
              ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
            },
            slow
              ? SLOW_ATTACH_MS
              : message.method === "_acpmux/attach"
                ? readable.has(String(message.params?.sessionId))
                  ? HOVER_ATTACH_MS
                  : ATTACH_MS
                : slowSideReads && sideRead(message.method)
                  ? SIDE_READ_MS
                  : CALL_MS,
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
    for (let attempt = 1; ; attempt++) {
      const warm = await browser.newPage();
      try {
        await warm.goto(url(chats[0].sessionId));
        await warm.getByText(chats[0].marker).waitFor({ timeout: 25_000 });
        await warm.close();
        break;
      } catch (error) {
        await warm.close();
        if (attempt === 3) throw error;
      }
    }
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    // Awaited so no lane interval outlives the run: the socket's `close` handler clears it, and a
    // live interval holds the loop until the file times out.
    await daemon?.stop(true);
  });

  /// What one measured open ran under: changes the lanes pushed during timing, and attaches it cost.
  /// A cached open attaches too (tail draws, then the attach overlays acpmux's state), so this
  /// shows cost, not kind.
  type Measured = { pushes: number; attaches: number };

  type Opened = {
    /// Ms from select to the first frame drawing this chat; null if never.
    drawn: number | null;
    /// Ms from select to the first frame whose header names this chat; null if none in the window.
    header: number | null;
    /// Frames after the draw where an already drawn row moved.
    shifted: number;
    /// The largest move of a drawn row, in pixels.
    moved: number;
    /// Frames after the draw where mounted rows left part of the transcript's view empty.
    blank: number;
    frames: number;
    /// The first frame that shifted or went blank, for the failure message.
    first: unknown;
    /// When each frame before the chat drew ran.
    cadence: number[];
    /// Transcript opacity on the draw frame: 1 is whole at once, less starts a fade-in.
    drawOpacity: number;
    /// Ms from the draw frame to the first full-opacity frame (0 if drawn whole).
    fadeMs: number;
    /// Longest gap between painted frames while the fade ran.
    fadeFrameMs: number;
    /// Frames where transcript opacity dropped or the page background changed: a flash.
    flashes: number;
    /// Properties and duration of animations on the transcript at the draw: a fade is opacity only.
    animated: { properties: string[]; duration: number }[];
  };

  /// Selects `sessionId` from the page and samples every frame until the chat has been drawn for
  /// `settleMs`: first draw, whether a drawn row moved, whether any frame left the view partly
  /// empty. Runs in the page (serialized) to see every frame.
  const openChat = async ({
    sessionId,
    marker,
    title,
    settleMs,
    limitMs,
  }: {
    sessionId: string;
    marker: string;
    title?: string;
    settleMs: number;
    limitMs: number;
  }) => {
    /// Whether the header names the chat: its title, in the header or the tab row's tools.
    const headerNames = () =>
      title !== undefined &&
      [...document.querySelectorAll<HTMLElement>(".acpmux-header, .acpmux-handoff-header-tools")].some((node) =>
        (node.textContent ?? "").includes(title),
      );
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    /// Each mounted row's top in the view, by its id.
    const rowTops = () => {
      const tops = new Map<string, number>();
      for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-row")) {
        const id = row.dataset.rowId;
        if (id) tops.set(id, row.getBoundingClientRect().top);
      }
      return tops;
    };
    /// What mounted rows cover of the transcript's view. Rows mount in runs of consecutive positions
    /// (one per place the reader has been), so the view is blank when it holds no row, when two runs
    /// leave a hole, or when a run stops short of an edge the chat continues past. Bands left empty
    /// on purpose (top padding at the first row, composer space under the last) are not holes.
    const coverage = () => {
      const view = scroller.getBoundingClientRect();
      const rows = [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")]
        .map((row) => ({ index: Number(row.getAttribute("aria-posinset")), rect: row.getBoundingClientRect() }))
        .sort((a, b) => a.index - b.index);
      const runs: { top: number; bottom: number }[] = [];
      rows.forEach((row, at) => {
        if (at > 0 && row.index === rows[at - 1].index + 1) runs.at(-1)!.bottom = row.rect.bottom;
        else runs.push({ top: row.rect.top, bottom: row.rect.bottom });
      });
      const seen = runs
        .map((run) => ({ top: Math.max(run.top, view.top), bottom: Math.min(run.bottom, view.bottom) }))
        .filter((run) => run.bottom - run.top > 0.5);
      const above = scroller.scrollTop > 0.5;
      const below = scroller.scrollTop < scroller.scrollHeight - scroller.clientHeight - 0.5;
      const hole =
        seen.length === 0 ||
        seen.some((run, at) => at > 0 && run.top - seen[at - 1].bottom > 1) ||
        (above && seen[0].top > view.top + 1) ||
        (below && seen.at(-1)!.bottom < view.bottom - 1);
      return { covered: !hole, rows: rows.length, seen, view: { top: view.top, bottom: view.bottom }, above, below };
    };
    const start = performance.now();
    let drawn: number | null = null;
    let header: number | null = null;
    let shifted = 0;
    let moved = 0;
    let blank = 0;
    let frames = 0;
    let first: unknown = null;
    let before: Map<string, number> | undefined;
    let scrollTop = scroller.scrollTop;
    /// Timing of each frame before the draw: waiting on acpmux is many short frames, the chat's first
    /// render one long one.
    const cadence: number[] = [];
    /// Transcript opacity as painted, and the page backdrop (shell or body): a fade only rises, and
    /// the backdrop never changes under a chat.
    const opacity = () => Number(getComputedStyle(scroller).opacity);
    const backdrop = () =>
      [document.body, document.querySelector<HTMLElement>(".acpmux-shell")]
        .map((node) => (node ? getComputedStyle(node).backgroundColor : ""))
        .join("|");
    let drawOpacity = 1;
    let fadeMs = 0;
    let fadeFrameMs = 0;
    let lastFrameAt = 0;
    let flashes = 0;
    let lastOpacity = 1;
    let lastBackdrop = backdrop();
    let animated: { properties: string[]; duration: number }[] = [];
    const result = new Promise<Opened>((resolve) => {
      window.cmuxAfterPaint(() => {
        const at = performance.now() - start;
        const shows = scroller.innerText.includes(marker);
        if (header === null && headerNames()) header = at;
        const seen = opacity();
        const behind = backdrop();
        if (behind !== lastBackdrop) {
          flashes += 1;
          first ??= { at, backdrop: { from: lastBackdrop, to: behind } };
        }
        lastBackdrop = behind;
        if (drawn === null) {
          cadence.push(Math.round(at));
          if (shows) {
            drawn = at;
            before = rowTops();
            scrollTop = scroller.scrollTop;
            drawOpacity = seen;
            lastOpacity = seen;
            animated = scroller.getAnimations().map((animation) => {
              const effect = animation.effect as KeyframeEffect | null;
              const timing = effect?.getComputedTiming();
              return {
                properties: [
                  ...new Set(
                    (effect?.getKeyframes() ?? []).flatMap((frame) =>
                      Object.keys(frame).filter(
                        (key) => !["offset", "computedOffset", "easing", "composite"].includes(key),
                      ),
                    ),
                  ),
                ],
                duration: Number(timing?.duration ?? 0),
              };
            });
          }
        } else {
          frames += 1;
          if (seen < lastOpacity - 0.001) {
            flashes += 1;
            first ??= { at, opacity: { from: lastOpacity, to: seen } };
          }
          if (lastOpacity < 0.999) fadeFrameMs = Math.max(fadeFrameMs, at - lastFrameAt);
          if (lastOpacity < 0.999 && seen >= 0.999) fadeMs = at - drawn;
          lastOpacity = seen;
          const covers = coverage();
          if (!covers.covered) {
            blank += 1;
            first ??= { at, ...covers };
          }
          const tops = rowTops();
          // The reader's own scroll or a follow to the bottom moves every row: only a frame that scrolled
          // nowhere can show a layout shift.
          if (scroller.scrollTop === scrollTop) {
            let worst = 0;
            for (const [id, top] of tops) {
              const was = before!.get(id);
              if (was !== undefined) worst = Math.max(worst, Math.abs(was - top));
            }
            if (worst > 1) {
              shifted += 1;
              moved = Math.max(moved, worst);
              first ??= { at, moved: worst };
            }
          }
          before = tops;
          scrollTop = scroller.scrollTop;
        }
        lastFrameAt = at;
        if (at < limitMs && (drawn === null || at < drawn + settleMs)) return;
        // A fade unfinished inside the window counts as the window's length.
        if (drawn !== null && lastOpacity < 0.999) fadeMs = at - drawn;
        resolve({
          drawn,
          header,
          shifted,
          moved,
          blank,
          frames,
          first,
          cadence,
          drawOpacity,
          fadeMs,
          fadeFrameMs,
          flashes,
          animated,
        });
        return false;
      });
    });
    const actions = (window as { cmuxAcpmuxActions?: Record<string, (params: object) => Promise<unknown>> })
      .cmuxAcpmuxActions;
    await actions?.["chat.select"]?.({ sessionId });
    return result;
  };

  /// `phase` names the budget explicitly: run names carry the load ("loaded cached"), and guessing
  /// from the name printed the cold budget for cached phases after a rename.
  const report = (name: string, phase: "cold" | "cached", opened: Opened[], during: Measured[] = []) => {
    const drawn = opened.map((entry) => entry.drawn ?? Number.POSITIVE_INFINITY);
    const worst = Math.max(...drawn);
    console.log(
      `chat-open-perf ${name}: draws ${drawn.map((ms) => (Number.isFinite(ms) ? ms.toFixed(0) : "never")).join("/")} ms ` +
        `(header ${opened.map((entry) => (entry.header === null ? "never" : entry.header.toFixed(0))).join("/")} ms) ` +
        `(worst ${Number.isFinite(worst) ? worst.toFixed(0) : "never"}), ` +
        `shifted frames ${opened.map((entry) => entry.shifted).join("/")} (worst move ${Math.max(...opened.map((entry) => entry.moved)).toFixed(1)} px), ` +
        `blank frames ${opened.map((entry) => entry.blank).join("/")}, ` +
        `frames ${opened.map((entry) => entry.frames).join("/")}, ` +
        `frames to the draw ${opened.map((entry) => entry.cadence.join(",")).join(" | ")}, ` +
        `opacity at the draw ${opened.map((entry) => entry.drawOpacity.toFixed(2)).join("/")}, ` +
        `fade ${opened.map((entry) => entry.fadeMs.toFixed(0)).join("/")} ms ` +
        `(longest frame in it ${opened.map((entry) => entry.fadeFrameMs.toFixed(0)).join("/")} ms), ` +
        `flashes ${opened.map((entry) => entry.flashes).join("/")}, ` +
        `animated ${JSON.stringify(opened.map((entry) => entry.animated))}` +
        (opened.some((entry) => entry.first)
          ? `, first bad frame ${JSON.stringify(opened.find((entry) => entry.first)!.first)}`
          : ""),
    );
    // What a passing run leaves behind. A passing file's log is discarded
    // (scripts/ci/run-webviews-tests.sh keeps only workflow annotations), so margins were visible only
    // on red runs. A notice survives. The brief's budget is named apart from the asserted ceiling
    // (brief plus the dev render frame): a cold open at 520 ms passes the ceiling yet misses Leo's ask
    // by 120 ms, and this line is all a green run shows.
    const asked = phase === "cached" ? CACHED_PAINT_MS : COLD_PAINT_MS;
    const cadence = opened.map((entry) => entry.cadence.length);
    console.log(
      `::notice title=chat-open-perf (${name})::worst draw ` +
        `${Number.isFinite(worst) ? worst.toFixed(0) : "never"} ms of ${asked} ms asked for ` +
        `(${asked + DEV_RENDER_MS} ms the ceiling here, the dev bundle's render frame on top), ` +
        `draw frame count ${cadence.join("/")}` +
        (phase === "cached" ? ` of ${CACHED_DRAW_FRAMES} allowed` : "") +
        `, shifted frames ${opened.reduce((all, entry) => all + entry.shifted, 0)}, ` +
        `fade ${opened.map((entry) => entry.fadeMs.toFixed(0)).join("/")} ms (opacity at the draw ${opened.map((entry) => entry.drawOpacity.toFixed(2)).join("/")}), ` +
        `flashes ${opened.reduce((all, entry) => all + entry.flashes, 0)}, ` +
        `blank frames ${opened.reduce((all, entry) => all + entry.blank, 0)}, ` +
        `${CHAT_COUNT} chats, ${CALL_MS} ms a call and ${ATTACH_MS} ms an attach` +
        // In the notice, not only the log: the load each window ran under says whether a loaded phase
        // measured anything, and a passing run keeps nothing else.
        (during.some((window) => window.pushes > 0)
          ? `, changes pushed while measured ${during.map((window) => window.pushes).join("/")}`
          : "") +
        (during.length > 0 ? `, attaches ${during.map((window) => window.attaches).join("/")}` : ""),
    );
    return worst;
  };

  /// Opens `picked` cold, then each again from the page's cache, and reports both phases.
  const openEachTwice = async (name: string) => {
    const page = await browser!.newPage({
      viewport: { width: 1000, height: 760 },
      ...(videoDir ? { recordVideo: { dir: videoDir, size: { width: 1000, height: 760 } } } : {}),
    });
    await installPaintedFrames(page);
    await page.goto(url(chats[0].sessionId));
    await page.getByText(chats[0].marker).waitFor();
    /// Changes sent and attaches cost while this one open was measured. Per window because totals hide
    /// when load arrived: lanes start when the socket opens, during the page load, so a total passes
    /// before any chat is opened, even if the load ended before timing.
    const during: Measured[] = [];
    const open = async (entry: (typeof chats)[number]) => {
      const pushesBefore = pushed;
      const attachesBefore = attaches;
      const opened = (await page.evaluate(
        `(${openChat.toString()})(${JSON.stringify({
          sessionId: entry.sessionId,
          marker: entry.marker,
          title: entry.title,
          settleMs: SETTLE_MS,
          limitMs: 8_000,
        })})`,
      )) as Opened;
      during.push({ pushes: pushed - pushesBefore, attaches: attaches - attachesBefore });
      return opened;
    };
    const cold: Opened[] = [];
    const cached: Opened[] = [];
    try {
      for (const entry of picked) cold.push(await open(entry));
      // Reopen each: the page already read all of these chats.
      for (const entry of picked) cached.push(await open(entry));
    } finally {
      // Always close, so a failed open leaves no page with its socket still reporting.
      await page.close();
    }

    const loadDuring = { cold: during.slice(0, picked.length), cached: during.slice(picked.length) };
    const worstCold = report(`${name} cold`, "cold", cold, loadDuring.cold);
    const worstCached = report(`${name} cached`, "cached", cached, loadDuring.cached);
    return { cold, cached, worstCold, worstCached, loadDuring };
  };

  /// Holds a run's two phases to the brief. `slack` (ms) is what the load phase may add over the quiet one; frame counts, which tell cached from cold, get the same limit either way.
  const holdToTheBrief = (
    { cold, cached, worstCold, worstCached }: Awaited<ReturnType<typeof openEachTwice>>,
    slack = 0,
  ) => {
    for (const opened of [...cold, ...cached]) {
      expect(opened.drawn).not.toBeNull();
      // Leo: "It should have no layout shift"; a row placed by estimate then by drawn height moves, which is the flicker.
      expect(opened.shifted).toBe(0);
      // Leo: "no blank-then-pop"; every frame from the first draws the transcript.
      expect(opened.blank).toBe(0);
      expect(opened.frames).toBeGreaterThan(5);
      // Leo, 2026-10-21: "does it still flash/flicker?" Opacity only rises once the chat drew; the backdrop never changes.
      expect(opened.flashes).toBe(0);
    }
    // Leo, 2026-10-21: "no layout shift then a fast fade in, instant if cached". A first-read chat draws in place, then fades in once: opacity only, within FADE_MS. Fade length is exact; the frames showing it get one dev-bundle frame of slack.
    for (const opened of cold) {
      expect(opened.drawOpacity).toBeLessThan(1);
      expect(opened.animated.length).toBeGreaterThan(0);
      for (const animation of opened.animated) {
        expect(animation.properties).toEqual(["opacity"]);
        expect(animation.duration).toBeLessThanOrEqual(FADE_MS);
      }
      expect(opened.fadeMs).toBeGreaterThan(0);
      expect(opened.fadeMs).toBeLessThanOrEqual(FADE_MS + Math.max(FADE_FRAME_SLACK_MS, opened.fadeFrameMs) + slack);
    }
    // A chat the page holds is whole on its first frame: no fade.
    for (const opened of cached) {
      expect(opened.drawOpacity).toBe(1);
      expect(opened.fadeMs).toBe(0);
      expect(opened.animated).toEqual([]);
    }
    // Leo: "instant if cached". A cached chat draws in the first frames after select, with no acpmux wait; a cold open takes ten-plus frames (log `draw frame count`). The budgets are a ceiling (brief plus the dev bundle's render frame), not the cold/cached line.
    for (const opened of cached) expect(opened.cadence.length).toBeLessThanOrEqual(CACHED_DRAW_FRAMES);
    expect(worstCached).toBeLessThan(CACHED_PAINT_MS + DEV_RENDER_MS + slack);
    expect(worstCold).toBeLessThan(COLD_PAINT_MS + DEV_RENDER_MS + slack);
  };

  test(`opening chats with ${CHAT_COUNT} in the list draws fast, with no shift and no blank frame`, async () => {
    holdToTheBrief(await openEachTwice("quiet"));
  });

  /// The transcript stays mounted across a switch, so a fade belongs to its own chat (Codex review of #24113): a held chat opened during a cold chat's fade shows whole, never under that fade.
  test("a cached chat opened while a cold chat fades in shows whole at once", async () => {
    const page = await browser!.newPage({ viewport: { width: 1000, height: 760 } });
    try {
      await installPaintedFrames(page);
      await page.goto(url(chats[0].sessionId));
      await page.getByText(chats[0].marker).waitFor();
      const [held, fresh] = [picked[0]!, picked[1]!];
      const opening = (entry: (typeof chats)[number], settleMs: number) =>
        `(${openChat.toString()})(${JSON.stringify({
          sessionId: entry.sessionId,
          marker: entry.marker,
          settleMs,
          limitMs: 8_000,
        })})`;
      // Read once, so the page holds it.
      await page.evaluate(opening(held, SETTLE_MS));
      // One page task: select the held chat on the cold one's first drawn frame, while its fade runs.
      const { cold, cached } = (await page.evaluate(
        `(async () => { const cold = await ${opening(fresh, 0)}; const cached = await ${opening(held, SETTLE_MS)}; return { cold, cached }; })()`,
      )) as { cold: Opened; cached: Opened };
      expect(cold.drawOpacity).toBeLessThan(1);
      expect(cached.drawn).not.toBeNull();
      expect(cached.drawOpacity).toBe(1);
      expect(cached.animated).toEqual([]);
      expect(cached.flashes).toBe(0);
    } finally {
      await page.close();
    }
  });

  /// A drawn row is never taken back to nothing (Codex review of #24113): if a cold chat's agent speaks while its attach is out, that live row draws whole, and the later read does not fade the transcript.
  test("a live row drawn before a slow chat is read shows whole, with no fade after", async () => {
    const page = await browser!.newPage({ viewport: { width: 1000, height: 760 } });
    try {
      await installPaintedFrames(page);
      await page.goto(url(chats[0].sessionId));
      await page.getByText(chats[0].marker).waitFor();
      const opened = (await page.evaluate(
        `(${openChat.toString()})(${JSON.stringify({
          sessionId: slowChat.sessionId,
          marker: LIVE_MARKER,
          title: slowChat.title,
          settleMs: SLOW_ATTACH_MS,
          limitMs: 8_000,
        })})`,
      )) as Opened;
      console.log(
        `chat-open-perf slow attach: live row ${opened.drawn?.toFixed(0) ?? "never"} ms, ` +
          `header ${opened.header?.toFixed(0) ?? "never"} ms (attach ${SLOW_ATTACH_MS} ms, hold 1500 ms)`,
      );
      expect(opened.drawn).not.toBeNull();
      expect(opened.drawOpacity).toBe(1);
      expect(opened.animated).toEqual([]);
      expect(opened.fadeMs).toBe(0);
      expect(opened.flashes).toBe(0);
      // The read landed: the chat's own tail is on screen.
      await page.getByText(slowChat.marker).waitFor({ timeout: 5_000 });
    } finally {
      await page.close();
    }
  });

  /// Leo, 2026-11-01: "loading into a chat and some of its recent messages ... it's not cached well enough nor prerendered/prefetched well enough" (HQ#5914, finding 2). A sidebar click opens a NEW page in a new tab; the sidebar forwards the hovered row to the on-screen chat (`chat.prefetch` with `hover`), which reads ahead and hands the tail to the app host, so the new page draws from that copy before its attach answers. Compared with an unhovered chat, measured from the page's `initialize` (excluding dev bundle load) and from navigation, to the frame the transcript shows.
  test("a chat the sidebar pointer rested on opens in a new tab before its attach answers", async () => {
    const hovered = [...Array(VISITS).keys()].map((at) => chats[22 + at * 11]!);
    const cold = [...Array(VISITS).keys()].map((at) => chats[23 + at * 11]!);
    for (const entry of [...hovered, ...cold]) readable.add(entry.sessionId);
    /// The app host for a page and, with `marker`, when the page first shows that line.
    const withHost = async (page: import("playwright").Page, marker?: string) => {
      await page.exposeFunction("cmuxHostTail", hostTail);
      await page.exposeFunction("cmuxDrawn", () => Date.now());
      await page.addInitScript((marker: string | null) => {
        const call = (window as unknown as { cmuxHostTail: (method: string, params: unknown) => Promise<unknown> })
          .cmuxHostTail;
        const host = {
          "chat.tail.get": (params: unknown) => call("chat.tail.get", params),
          "chat.tail": (params: unknown) => call("chat.tail", params),
        };
        // The page installs its own actions over this; the host's two stay beside them.
        let actions: Record<string, unknown> = { ...host };
        Object.defineProperty(window, "cmuxAcpmuxActions", {
          configurable: true,
          get: () => actions,
          set: (value) => {
            actions = Object.assign(value ?? {}, host);
          },
        });
        if (!marker) return;
        const look = () => {
          if (document.body?.textContent?.includes(marker)) {
            const drawn = (window as unknown as { cmuxDrawn: () => Promise<number> }).cmuxDrawn();
            (window as unknown as { drawnAt: Promise<number> }).drawnAt = drawn;
            (window as unknown as { navigatedAt: number }).navigatedAt = performance.now();
            return;
          }
          // raf-read: init script before any painted-frames hook; it only checks the tail's line in the DOM, same for both arms, so no bias.
          requestAnimationFrame(look);
        };
        // raf-read: as above.
        requestAnimationFrame(look);
      }, marker ?? null);
    };
    const worker = await browser!.newPage({ viewport: { width: 1000, height: 760 } });
    type NewTab = { connect: number; navigation: number; beforeAttach: boolean; hostHeld: boolean };
    const results: { hovered: NewTab[]; cold: NewTab[] } = { hovered: [], cold: [] };
    try {
      await withHost(worker);
      await worker.goto(url(chats[0].sessionId));
      await worker.getByText(chats[0].marker).waitFor();
      const newTab = async (entry: (typeof chats)[number]): Promise<NewTab> => {
        const page = await browser!.newPage({ viewport: { width: 1000, height: 760 } });
        try {
          await withHost(page, entry.marker);
          await page.goto(url(entry.sessionId));
          await page.waitForFunction(() => (window as unknown as { drawnAt?: unknown }).drawnAt !== undefined);
          const drawnAt = (await page.evaluate(
            () => (window as unknown as { drawnAt: Promise<number> }).drawnAt,
          )) as number;
          const navigation = (await page.evaluate(
            () => (window as unknown as { navigatedAt: number }).navigatedAt,
          )) as number;
          const connectedAt = initializedAt;
          // With a host-copy draw, the attach answers after the draw.
          await page.getByText(entry.marker).waitFor();
          const attachedAt = attachAnsweredAt.get(entry.sessionId) ?? Number.POSITIVE_INFINITY;
          return {
            connect: drawnAt - connectedAt,
            navigation,
            beforeAttach: drawnAt < attachedAt,
            hostHeld: hostTails.has(entry.sessionId),
          };
        } finally {
          await page.close();
        }
      };
      for (let at = 0; at < VISITS; at += 1) {
        // A new tab on a chat nobody hovered.
        results.cold.push(await newTab(cold[at]!));
        // Pointer rests on a row: the sidebar forwards it to the on-screen chat.
        const target = hovered[at]!;
        const written = new Promise<void>((resolve) => {
          hostWrites.set(target.sessionId, resolve);
          // fixed-wait: a page never handed the chat (the base) is measured cold after this deadline.
          setTimeout(resolve, 1_500);
        });
        await worker.evaluate(
          (sessionId) =>
            (window as unknown as { cmuxAcpmuxActions: Record<string, (params: object) => Promise<unknown>> })
              .cmuxAcpmuxActions["chat.prefetch"]!({ sessionId, hover: true }),
          target.sessionId,
        );
        await written;
        hostWrites.delete(target.sessionId);
        results.hovered.push(await newTab(target));
      }
    } finally {
      await worker.close();
      readable.clear();
    }
    const line = (name: string, tabs: NewTab[]) =>
      console.log(
        `chat-open-perf new tab ${name}: from connect ${tabs.map((tab) => tab.connect.toFixed(0)).join("/")} ms, ` +
          `from navigation ${tabs.map((tab) => tab.navigation.toFixed(0)).join("/")} ms, ` +
          `drawn before its attach ${tabs.map((tab) => (tab.beforeAttach ? "yes" : "no")).join("/")}`,
      );
    line("cold", results.cold);
    line("hovered", results.hovered);
    for (const tab of results.cold) expect(tab.beforeAttach).toBe(false);
    for (const tab of results.hovered) {
      expect(tab.hostHeld).toBe(true);
      expect(tab.beforeAttach).toBe(true);
    }
  });

  /// The other half of Leo's ask: "even with a high number of chats and high load?". Every working chat reports a change while chats open, each newer than all listed, so the client rebuilds and re-sorts twenty times a second (a person with forty agents running). A cached open must still land on the same frame.
  ///
  /// Millisecond budgets get the dev bundle's render frame again as slack; the test guards what load may not change: a cached open draws within ``CACHED_DRAW_FRAMES`` frames, and no frame shifts a row or goes blank.
  test(`opening chats with ${BUSY_LANES} chats working draws fast, with no shift and no blank frame`, async () => {
    busy = true;
    try {
      const run = await openEachTwice("loaded");
      // Load must be on during each measured open: a window is the draw plus SETTLE_MS, so half the settle's ticks is a floor no real window misses and a silent end of load fails. Min 1, so a large BUSY_TICK_MS cannot make it zero.
      const leastPerWindow = Math.max(1, Math.floor(SETTLE_MS / BUSY_TICK_MS / 2));
      const expected = picked.map(() => "loaded" as const);
      // Per phase, in place, so the red names the quiet window rather than a bare number of six.
      expect(
        Object.fromEntries(
          Object.entries(run.loadDuring).map(([phase, windows]) => [
            phase,
            windows.map((window) => (window.pushes >= leastPerWindow ? "loaded" : window.pushes)),
          ]),
        ),
      ).toEqual({ cold: expected, cached: expected });
      holdToTheBrief(run, DEV_RENDER_MS);
    } finally {
      busy = false;
    }
  });

  /// HQ#5914, finding 3: the chat's permission groups and handoff, read with its attach, answer after it (busy permission store). Rows draw on the attach page, not the slowest read, with the same no-shift, no-blank rules.
  test("opening chats whose side reads outlast the attach draws on the attach", async () => {
    slowSideReads = true;
    try {
      const run = await openEachTwice("side reads");
      holdToTheBrief(run);
    } finally {
      slowSideReads = false;
    }
  });
});
