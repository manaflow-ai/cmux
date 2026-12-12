// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A stand-in acpmux daemon and the pane's dev entry for the agent-chat papercut tests (Leo
// 2026-10-19): one chat of `turns` finished turns, and optionally a last turn still running two
// commands. Real Chromium from Playwright.
import path from "node:path";
import type { Browser, Page, Request } from "playwright";
import type { PluginOption } from "vite";
import { installPaintedFrames } from "./paintedFrames";

/** How long a pane waits for its chat's first row before it fails, naming what the page showed. */
const FIRST_ROW_MS = 120_000;
/** How often `open` looks for a load that ERR_NETWORK_CHANGED broke, and how many times it loads one again. */
const NETWORK_POLL_MS = 5_000;
const NETWORK_RELOADS = 3;
import { warmViteServer } from "./warmDevServer";

/// Waits for `ready` (given the ms it may take) on a page that is loading, and loads the page again when
/// Chromium failed its loads with net::ERR_NETWORK_CHANGED. A runner whose network interfaces change
/// while a page loads (a container or tunnel coming up) fails the page's module loads that way and the
/// page never boots (rows 0, no scroller, no text): chat-flow-shift-budget's chromium compaction-steer,
/// typing and reload each sat out a whole 120 s on it. At most NETWORK_RELOADS loads again, as
/// bench/chat-100k-flat.bench.ts does; any other stall still waits `timeoutMs` and throws `ready`'s error.
/// `load` starts the load (`goto`, `reload`) once the watch is on, so no failure goes unseen.
export async function loadThroughNetworkChange(
  page: Page,
  load: () => Promise<unknown>,
  ready: (timeout: number) => Promise<unknown>,
  timeoutMs: number,
  note: (line: string) => void = () => {},
): Promise<void> {
  let changes = 0;
  const failed = (request: Request) => {
    if (request.failure()?.errorText.includes("ERR_NETWORK_CHANGED")) changes += 1;
  };
  page.on("requestfailed", failed);
  try {
    await load();
    const deadline = Date.now() + timeoutMs;
    for (let reloads = 0; ;) {
      try {
        await ready(Math.max(1, Math.min(NETWORK_POLL_MS, deadline - Date.now())));
        return;
      } catch (error) {
        if (Date.now() >= deadline) throw error;
        if (changes > 0 && reloads < NETWORK_RELOADS) {
          reloads += 1;
          changes = 0;
          note(`reload ${reloads}: the page load failed with net::ERR_NETWORK_CHANGED`);
          await page.reload();
        }
      }
    }
  } finally {
    page.off("requestfailed", failed);
  }
}

export const PAPERCUT_CHAT = "0190a000-0000-7000-8000-00000000fc01";
const START = Date.UTC(2026, 9, 19, 9, 0, 0);

const update = (update: Record<string, unknown>) => ({
  method: "session/update",
  params: { sessionId: "agent-1", update },
});

export type PapercutStep = [dir: string, kind: string, msg: Record<string, unknown>, at?: number];
type Step = PapercutStep;

/// `extra` steps follow the chat's last turn (inside the running turn when `running`); `lead` steps
/// come first, before the first turn; `session` adds to or replaces the chat's summary fields (a
/// queue, say). `answer` writes turn n's reply (it should start `Answer n:`, which the lanes wait for).
export function papercutEvents({
  turns,
  running,
  extra = [],
  lead = [],
  session: fields = {},
  answer = (n) => `Answer ${n}: the checks on the merged head are green.`,
}: {
  turns: number;
  running: boolean;
  extra?: Step[];
  lead?: Step[];
  session?: Record<string, unknown>;
  answer?: (n: number) => string;
}) {
  const steps: Step[] = [];
  let clock = START;
  for (const [dir, kind, msg, at] of lead) steps.push([dir, kind, msg, at ?? clock]);
  for (let n = 1; n <= turns; n++) {
    steps.push(["mux", "user_message", { text: `Question ${n}` }, clock]);
    steps.push(["mux", "turn_started", {}, clock]);
    clock += 2000;
    steps.push([
      "in",
      "agent_message_chunk",
      update({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: answer(n) },
      }),
      clock,
    ]);
    steps.push(["mux", "turn_result", { status: "completed" }, clock]);
    clock += 1000;
  }
  if (running) {
    steps.push(["mux", "user_message", { text: "Run the checks", promptId: "p-run", turnId: "turn-run" }, clock]);
    steps.push(["mux", "turn_started", {}, clock]);
    for (const id of ["r1", "r2"]) {
      const command = `bun test ${id}`;
      steps.push([
        "in",
        "tool_call",
        update({
          sessionUpdate: "tool_call",
          toolCallId: id,
          title: command,
          kind: "execute",
          status: "in_progress",
          rawInput: { command },
        }),
        clock,
      ]);
    }
  }
  for (const [dir, kind, msg, at] of extra) steps.push([dir, kind, msg, at ?? clock]);
  const events = steps.map(([dir, kind, msg, at], index) => ({
    sessionId: PAPERCUT_CHAT,
    seq: index + 1,
    at: at ?? START,
    dir,
    kind,
    msg,
  }));
  const session = {
    sessionId: PAPERCUT_CHAT,
    cwd: "/home/dev/cmux",
    title: "Papercuts",
    harness: "claude",
    family: "claude",
    status: running ? "running" : "ready",
    ...(running ? { turn: { turnId: "turn-run", promptId: "p-run", startedAt: clock, prompt: "Run the checks" } } : {}),
    turnCount: turns + (running ? 1 : 0),
    updatedAt: clock,
    lastSeq: events.length,
    ...fields,
  };
  return { events, session };
}

/// Starts the stand-in daemon and the dev server; returns `open`, `close`, `drop` and `methods`. `open` waits
/// for the last answer, or for `ready` (a selector) when the chat's end shows something else;
/// `methods` lists every method the pages sent the daemon, in order (a stop is `session/cancel`);
/// `drop` closes every page's socket, as an acpmux restart does, and the pages connect again.
export async function papercutPane(
  browser: () => Browser,
  options: {
    turns: number;
    running: boolean;
    extra?: PapercutStep[];
    lead?: PapercutStep[];
    session?: Record<string, unknown>;
    /// Writes turn n's reply (see `papercutEvents`).
    answer?: (n: number) => string;
    ready?: string;
    /// With `ready`, waits for its newest (last) match to be in the DOM, not its first to show: in a chat
    /// grown past the transcript's mounted history (HISTORY_VIEWPORTS) the first match is shelved or not
    /// mounted at all, and the newest row can be one that draws nothing (a turn's summary row).
    readyNewest?: boolean;
    /// Attach sends only the newest `attachPage` records and pages older ones in through
    /// `_acpmux/events` (`beforeSeq`, `limit`), as acpmux does for a long chat. Unset, attach sends all.
    attachPage?: number;
    /// The attach answer's `readThrough` (the person's persisted seen cursor, hub/seen.rs) while
    /// `seen.seq` is set: the pane draws its New line after that record (SinceDivider.tsx).
    seen?: { seq?: number };
    /// Each `_acpmux/events` answer (an older page) is sent this many ms late, as a read from a
    /// remote or busy acpmux lands. Unset, it is answered at once.
    eventsLatencyMs?: number;
    /// Answer as acpmux does for a long chat: the prompt index (`hub/paging.rs` `prompt_index`, every
    /// prompt before `beforeSeq` in one reply) and the attach's `turnOpener`. Unset, the index is
    /// answered as a page and the attach names no opener (the lanes written against that keep it).
    daemonIndexes?: boolean;
    /// Serve a production build of the pane (vite build of its dev entry) instead of the dev server,
    /// for timing: the dev server runs React's development build. `minify: false` keeps function
    /// names for a profile.
    production?: { minify?: boolean };
    /// Additional chats reuse these fixture events with their own identity and folder.
    otherSessions?: Array<{ sessionId: string; cwd: string }>;
    /// Test-only Vite plugins, kept optional so existing papercut lanes stay unchanged.
    vitePlugins?: PluginOption[];
    /// Delay older-history replies to exercise the native scroll path while a page is in flight.
    historyDelayMs?: number;
    /// Older pages (`_acpmux/events` with `beforeSeq`) honor the asked `limit` and `maxBytes` as acpmux
    /// does (`hub/paging.rs`), instead of the `attachPage` size: a scroll-up bench reads the page sizes
    /// the pane asks for (direct.ts OLDER_PAGE_RECORDS, OLDER_PAGE_BYTES).
    askedPageSize?: boolean;
    /// Answer `_acpmux/events` reads forward from `afterSeq` (a reconnect's hole read) with the
    /// records after it. Unset, they are answered empty.
    forwardReads?: boolean;
  },
) {
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "../..");
  const { events, session } = papercutEvents(options);
  const methods: string[] = [];
  const history = { requests: [] as (number | undefined)[], inFlight: 0, maxInFlight: 0 };
  const sockets = new Set<{ close(code?: number, reason?: string): void }>();
  const sessions = [session, ...(options.otherSessions ?? []).map((other) => ({ ...session, ...other }))];
  const answer = (method: string, params?: Record<string, any>): unknown => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions };
      case "_acpmux/attach": {
        const selected = sessions.find((one) => one.sessionId === params?.sessionId) ?? session;
        const from = options.attachPage ? Math.max(0, events.length - options.attachPage) : 0;
        // acpmux names the opener of the turn its page starts inside with the page
        // (`server/requests/turn_opener.rs`); without it the pane waits on a read of its own.
        let turnOpener: (typeof events)[number] | null = null;
        for (let at = from - 1; options.daemonIndexes && at >= 0 && from > 0; at--) {
          const event = events[at]!;
          if (event.kind === "user_message" && event.dir === "mux") {
            turnOpener = { ...event, sessionId: selected.sessionId };
            break;
          }
        }
        return {
          session: selected,
          lastSeq: events.length,
          events: events.slice(from).map((event) => ({ ...event, sessionId: selected.sessionId })),
          hasMore: from > 0,
          ...(options.seen?.seq !== undefined ? { readThrough: options.seen.seq } : {}),
          ...(options.daemonIndexes && options.attachPage ? { turnOpener } : {}),
        };
      }
      case "_acpmux/events": {
        const before = typeof params?.beforeSeq === "number" ? params.beforeSeq : undefined;
        // A read forward from `afterSeq` (a reconnect bridging what it holds to the attach's page):
        // oldest first, at most `limit`, as acpmux answers it. Only with `forwardReads`, so the lanes
        // written against the empty answer keep it.
        if (options.forwardReads && before === undefined && typeof params?.afterSeq === "number") {
          const newer = events.filter((event) => event.seq > params.afterSeq);
          const limit = Number(params?.limit) || 5_000;
          return { events: newer.slice(0, limit), hasMore: newer.length > limit, lastSeq: events.length };
        }
        if (!options.attachPage || before === undefined) return { events: [], hasMore: false, lastSeq: events.length };
        // The prompt index (`hub/paging.rs` `prompt_index`): every prompt before `beforeSeq`, in one
        // reply. Answered as a page instead, the rail and the room above the rows read a long chat
        // as a few prompts long.
        if (options.daemonIndexes && params?.promptIndex === true)
          return {
            events: events.filter(
              (event) => event.seq < before && event.kind === "user_message" && event.dir === "mux",
            ),
            hasMore: false,
            lastSeq: events.length,
          };
        const end = Math.max(0, before - 1);
        if (options.askedPageSize) {
          // Newest first back from `beforeSeq`, to `limit` records or `maxBytes` of them (at least one).
          const limit = Number(params?.limit) || options.attachPage;
          const maxBytes = Number(params?.maxBytes) || Infinity;
          let start = end;
          let bytes = 0;
          while (start > 0 && end - start < limit) {
            const size = JSON.stringify(events[start - 1]).length;
            if (end - start > 0 && bytes + size > maxBytes) break;
            bytes += size;
            start -= 1;
          }
          return { events: events.slice(start, end), hasMore: start > 0, lastSeq: events.length };
        }
        const start = Math.max(0, end - Math.min(options.attachPage, Number(params?.limit) || options.attachPage));
        return { events: events.slice(start, end), hasMore: start > 0, lastSeq: events.length };
      }
      default:
        return null;
    }
  };
  /// Every `session/prompt` the page sent, with its params (`_meta.acpmux.promptId`).
  const prompts: Record<string, any>[] = [];
  /// While `ms` is over 0, every reply is sent that many ms late (`slowReplies.ms = 8000`).
  const slowReplies = { ms: 0 };
  /// Added to every later record's time (ms): `clock.offset += 2 * 3600_000` makes the next prompt come
  /// two hours after the last answer, as a person's return does (a centered timestamp line above it).
  const clock = { offset: 0 };
  let socket: { send(data: string): void; close(): void } | undefined;
  /// An acpmux record, appended to the log (a later attach replays it) and sent to the attached page.
  const record = (kind: string, msg: Record<string, unknown>, dir = "mux") => {
    const event = { sessionId: PAPERCUT_CHAT, seq: events.length + 1, at: Date.now() + clock.offset, dir, kind, msg };
    events.push(event);
    (session as { lastSeq: number }).lastSeq = event.seq;
    socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
  };
  /// `count` records appended to the log and sent to no page (they land while the pages are away).
  const recordAway = (count: number, kind: string, msg: Record<string, unknown>, dir = "mux") => {
    for (let n = 0; n < count; n++)
      events.push({ sessionId: PAPERCUT_CHAT, seq: events.length + 1, at: Date.now() + clock.offset, dir, kind, msg });
    (session as { lastSeq: number }).lastSeq = events.length;
  };
  /// The connection drops (acpmux restarted): the page connects again and reads the log again.
  const drop = () => {
    for (const socket of sockets) socket.close(1012, "restart");
  };
  /// Waiters for a method's next send: `sent(method, after)` settles once the pages have sent `method`
  /// more than `after` times (an event, not a poll).
  const waiters: { method: string; after: number; done: () => void }[] = [];
  const count = (method: string) => methods.filter((sent) => sent === method).length;
  const sent = (method: string, after: number) =>
    count(method) > after ? Promise.resolve() : new Promise<void>((done) => void waiters.push({ method, after, done }));
  /// Requests whose replies the stand-in holds, as a busy acpmux does: `stall(methods)` holds each
  /// later request of those methods unanswered, and `stall([])` answers every held one, in order.
  const stalled = { methods: new Set<string>(), held: [] as (() => void)[] };
  const stall = (methods: string[]) => {
    stalled.methods = new Set(methods);
    if (methods.length) return;
    for (const reply of stalled.held.splice(0)) {
      try {
        reply();
      } catch {
        // The page's socket closed meanwhile: its reconnect asks again.
      }
    }
  };
  const daemon = Bun.serve({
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
        methods.push(message.method);
        if (message.method === "_acpmux/events") {
          history.requests.push(typeof message.params?.beforeSeq === "number" ? message.params.beforeSeq : undefined);
        }
        for (const waiter of waiters.filter((one) => one.method === message.method && count(one.method) > one.after)) {
          waiters.splice(waiters.indexOf(waiter), 1);
          waiter.done();
        }
        socket = ws;
        if (message.method === "session/prompt") prompts.push(message.params ?? {});
        if (message.id !== undefined) {
          const reply = () =>
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params) }));
          const slow = slowReplies.ms;
          if (stalled.methods.has(message.method)) stalled.held.push(reply);
          else if (slow > 0) {
            // A slow acpmux (5–12 s replies, Leo 2026-11-18): every answer lands that late.
            // fixed-wait: the daemon's latency is the condition under test.
            setTimeout(reply, slow);
          } else if (message.method === "_acpmux/events" && options.historyDelayMs) {
            history.inFlight += 1;
            history.maxInFlight = Math.max(history.maxInFlight, history.inFlight);
            setTimeout(() => {
              history.inFlight -= 1;
              reply();
            }, options.historyDelayMs);
          } else if (message.method === "_acpmux/events" && options.eventsLatencyMs) {
            // The page as it stood when asked, sent after the latency.
            const answered = JSON.stringify({
              jsonrpc: "2.0",
              id: message.id,
              result: answer(message.method, message.params),
            });
            // fixed-wait: the page read's latency is the condition under test.
            setTimeout(() => ws.send(answered), options.eventsLatencyMs);
          } else reply();
        }
      },
    },
  });
  let pagePort: number;
  let stopPages: () => Promise<void>;
  if (options.production) {
    const { build } = await import("vite");
    const fs = await import("node:fs");
    const os = await import("node:os");
    const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "papercut-pane-"));
    await build({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      build: { outDir: out, emptyOutDir: true, ...(options.production.minify === false ? { minify: false } : {}) },
      logLevel: "error",
      plugins: options.vitePlugins,
    });
    const statics = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        const pathname = new URL(request.url).pathname;
        const file = Bun.file(path.join(out, pathname === "/" ? "index.html" : pathname));
        return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
      },
    });
    pagePort = statics.port!;
    stopPages = async () => {
      await statics.stop(true);
      fs.rmSync(out, { recursive: true, force: true });
    };
  } else {
    const vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
      plugins: options.vitePlugins,
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    pagePort = (vite.httpServer!.address() as { port: number }).port;
    stopPages = () => vite.close();
  }
  /// `prepare` runs before the page loads (a test's stand-in for the App's actions, say). `scale` and
  /// `colorScheme` are for stills: a 2x page, light or dark.
  const open = async (
    viewport: { width: number; height: number; scale?: number; colorScheme?: "light" | "dark" } = {
      width: 900,
      height: 700,
    },
    prepare?: (page: Page) => Promise<void>,
  ): Promise<Page> => {
    const { scale, colorScheme, ...size } = viewport;
    // PAPERCUT_VIDEO_DIR: each page is filmed there (a webm per page, written when it closes), for a
    // before/after of a flow.
    const videoDir = process.env.PAPERCUT_VIDEO_DIR;
    const page = await browser().newPage({
      viewport: size,
      deviceScaleFactor: scale,
      colorScheme,
      ...(videoDir ? { recordVideo: { dir: videoDir, size } } : {}),
    });
    // What the page said while it opened: named when its first row never arrives.
    const said: string[] = [];
    const hear = (line: string) => said.length < 40 && said.push(line.slice(0, 240));
    page.on("pageerror", (error) => hear(`pageerror ${error.message}`));
    page.on("console", (message) => {
      if (message.type() === "error" || message.type() === "warning") hear(`${message.type()} ${message.text()}`);
    });
    page.on("crash", () => hear("crash"));
    page.on("requestfailed", (request) => hear(`requestfailed ${request.url()} ${request.failure()?.errorText ?? ""}`));
    await installPaintedFrames(page);
    await prepare?.(page);
    const port = pagePort;
    const endpoint = `ws://127.0.0.1:${daemon.port}/`;
    // The chat is up once its last seeded answer is in the DOM. Attached, not visible: a chat that
    // grew past one window below it shelves that row (content-visibility: hidden, #58987
    // conversation/shelvedRows.ts), which Playwright reads as hidden though the chat drew.
    const firstRow = options.ready ?? `text "Answer ${options.turns}:"`;
    const arrived = (timeout: number) =>
      options.ready
        ? options.readyNewest
          ? page.locator(options.ready).last().waitFor({ state: "attached", timeout })
          : page.locator(options.ready).first().waitFor({ timeout })
        : page.getByText(`Answer ${options.turns}:`, { exact: false }).first().waitFor({ state: "attached", timeout });
    try {
      await loadThroughNetworkChange(
        page,
        () =>
          page.goto(
            `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${PAPERCUT_CHAT}`,
          ),
        arrived,
        FIRST_ROW_MS,
        hear,
      );
    } catch (error) {
      const shown = await page
        .evaluate(() => ({
          rows: document.querySelectorAll(".acpmux-row[data-row-id]").length,
          scroller: document.querySelector(".acpmux-scroll") !== null,
          text: document.body.innerText.slice(0, 300),
        }))
        .catch((reason: unknown) => String(reason));
      throw new Error(
        `papercut pane: the chat's first row (${firstRow}) never arrived in ${FIRST_ROW_MS / 1000} s; the page showed ${JSON.stringify(shown)}; it said:\n  ${said.join("\n  ") || "(nothing)"}\n${String(error).slice(0, 300)}`,
      );
    }
    // Rows place by their drawn heights a frame after they mount: wait until no animation runs and
    // the transcript has held its scroll position over three painted frames.
    await page.evaluate(async () => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
      const finite = () =>
        document.getAnimations().filter((animation) => animation.effect?.getComputedTiming().endTime !== Infinity);
      for (let tries = 0; tries < 20; tries++) {
        await Promise.all(finite().map((animation) => animation.finished.catch(() => undefined)));
        await new Promise<void>((resolve) => {
          let last = -1;
          let still = 0;
          window.cmuxAfterPaint(() => {
            const top = scroller?.scrollTop ?? 0;
            still = top === last ? still + 1 : 0;
            last = top;
            if (still < 2) return true;
            resolve();
            return false;
          });
        });
        if (finite().every((animation) => animation.playState !== "running")) return;
      }
    });
    return page;
  };
  const close = async () => {
    await stopPages();
    await daemon.stop(true);
  };
  /// The chat's page address, for a page this helper does not open (support/frames120.ts's 120 Hz one).
  const address = () =>
    `http://127.0.0.1:${pagePort}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&session=${PAPERCUT_CHAT}`;
  return {
    open,
    close,
    methods,
    prompts,
    record,
    recordAway,
    drop,
    sent,
    address,
    history,
    stall,
    slowReplies,
    clock,
    lastSeq: () => events.length,
  };
}

/// Settings > Agent Chat > Session Info: Push always (or back to the default), as the host's `display`
/// event sets it (chatDisplay.ts). By default Session Info floats and never takes a column.
export async function sessionInfoPushAlways(page: Page, on = true) {
  await page.evaluate(async (on) => {
    // The pane's dev server serves src/agent-session/acpmux at its root (vite.config.acpmux-pane.mjs),
    // so this is the module the page already loaded.
    const url = "/chatDisplay.ts";
    const display = (await import(/* @vite-ignore */ url)) as { setChatDisplay(value: unknown): void };
    display.setChatDisplay({ "agentPane.display.sessionInfo.placement": on ? "push" : "overlay" });
  }, on);
}
