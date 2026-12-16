// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts, not shipped UI.
// Proof media, not a gate: the relaunch chat copy's scroll rail, loading and loaded, recorded as video and
// stills (manaflow-ai/cmux#82768; Leo, 2026-12-13: "the placeholder scroll rail is kinda bad sometimes because it
// causes doubling ups.. maybe we should justnot have the scrol rail skeleton placeholder drawn"; 2026-12-16: "you
// need to be able to set up loading/loaded states with history").
//
// The chat-copy-dock-swap harness (production pane, as the app serves it): a warm load of a chat with history
// writes its copy; the relaunch serves that copy while acpmux refuses the socket for DOWN_MS (loading: the copy
// is up, the live page streams its history in behind it), then the live page swaps in (loaded). Between the two
// loads the chat grew (more prompts, as when it kept running in another window), so a copy's rail has a different
// tick count and length than the live one. Every painted frame records which rails and ticks show, from the copy
// and from the live page.
//
// Runs only with CMUX_PROOF_OUT set (a folder): video, stills and frames.json go there.
//   CMUX_BROWSER_TESTS=1 CMUX_PROOF_OUT=/tmp/proof bun test test/proof/relaunch-rail.proof.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium, type Browser, type BrowserContext, type Page } from "playwright";
import { TRANSCRIPT_ROW } from "../../src/agent-session/acpmux/transcriptSelectors";
import { newestPage } from "../../bench/daemonPage";
import { snapshotCss } from "../../scripts/agent-pane/snapshotCss.mjs";
import {
  PAGE_STYLE_ID,
  SNAPSHOT_BOOT_GLOBAL,
  SNAPSHOT_GLOBAL,
  SNAPSHOT_HOST_TAG,
  SNAPSHOT_THEME_GLOBAL,
  type ChatSnapshot,
} from "../../src/agent-session/acpmux/chatSnapshot/shared";
import { installPaintedFrames } from "../support/paintedFrames";
import { PAPERCUT_CHAT, papercutEvents } from "../support/papercutChat";
import { requireBrowserLane } from "../support/requireBrowserLane";

await requireBrowserLane("relaunch-rail.proof.test.ts", async () => {
  setDefaultTimeout(600_000);
  const proofOut = process.env.CMUX_PROOF_OUT;
  if (!proofOut) {
    describe.skip("relaunch rail proof", () => test("needs CMUX_PROOF_OUT", () => {}));
    return;
  }
  fs.mkdirSync(proofOut, { recursive: true });
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("chat-copy-dock-swap: skipping (run `bunx playwright install chromium`)");
    describe.skip("chat copy dock swap", () => test("chromium", () => {}));
    return;
  }
  const webviews = path.resolve(import.meta.dir, "../..");
  const chatSnapshotSource = path.join(webviews, "src/agent-session/acpmux/chatSnapshot");
  /// The chat when its copy was written, and when it is opened again (it grew meanwhile).
  const WARM_TURNS = 24;
  const LIVE_TURNS = 40;
  let turns = WARM_TURNS;
  /// acpmux refuses the socket this long from navigation, as while it restarts after an update.
  const DOWN_MS = 4000;
  // How long the kept tail is withheld on the relaunch, so the loading state lasts the same on both builds.
  const TAIL_HOLD_MS = 3500;
  const RECORD_MS = DOWN_MS + 4000;
  const THEME = "test-theme";
  const VIEWPORT = { width: 1200, height: 800 };
  const SETTLE_QUIET_MS = 600;

  /// A chat state the copy may draw in the dock. `warmDock` is a dock marker (see `recordFrames`)
  /// the warm load waits for before it writes the copy. `relaunch` is the state at the relaunch when it
  /// changed meanwhile; there the rows may settle in one move, once acpmux's state comes, never at
  /// the swap.
  type State = { session: Record<string, unknown>; queue: unknown[] };
  type Scenario = State & { name: string; warmDock?: string; relaunch?: State & { dock: string } };
  const QUEUED = [{ promptId: "q1", prompt: "Then check the release notes." }];
  const SCENARIOS: Scenario[] = [
    {
      name: "autoResume",
      // acpmux's RetrySummary on the session row: attempt 2 of 4, due well after the run.
      session: { retry: { attempt: 2, of: 4, reason: "capacity", nextAt: Date.now() + 3_600_000 } },
      queue: [],
      warmDock: "retry",
    },
    { name: "plain", session: {}, queue: [] },
    { name: "queued", session: { queue: QUEUED }, queue: QUEUED, warmDock: "queue" },
    // The queued prompt was sent while the app was closed: the copy draws it, acpmux no longer has it.
    {
      name: "queue sent meanwhile",
      session: { queue: QUEUED },
      queue: QUEUED,
      warmDock: "queue",
      relaunch: { session: {}, queue: [], dock: "" },
    },
  ];
  let scenario = SCENARIOS[1]!;
  let chat = papercutEvents({ turns, running: false, session: scenario.session });
  let queue: unknown[] = [];
  const use = (next: State) => {
    queue = next.queue;
    chat = papercutEvents({ turns, running: false, session: next.session });
  };
  const newest = (limit: number, beforeSeq = Infinity, maxBytes?: unknown) =>
    newestPage(chat.events, { limit, beforeSeq, maxBytes });
  const keptTail = () => ({
    events: newest(400).page,
    summary: chat.session,
    historyExhausted: chat.events.length <= 400,
    queue,
    configSeq: 0,
    usageFromSeq: 0,
  });
  const answer = (method: string, params: Record<string, unknown> = {}): unknown => {
    const { events, session } = chat;
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach": {
        const { page, hasMore } = newest(Number(params.limit ?? 400), Infinity, params.maxBytes);
        return { session, lastSeq: events.at(-1)?.seq ?? 0, events: page, hasMore };
      }
      case "_acpmux/events": {
        if (params.promptIndex === true) {
          const prompts = events
            .filter((event) => event.kind === "user_message")
            .map((event) => ({ ...event, msg: { text: String((event.msg as { text?: string }).text ?? "") } }));
          return { events: prompts, hasMore: false, lastSeq: events.at(-1)?.seq ?? 0 };
        }
        if (params.beforeSeq !== undefined) {
          const { page, hasMore } = newest(Number(params.limit ?? 400), Number(params.beforeSeq), params.maxBytes);
          return { events: page, hasMore, lastSeq: events.at(-1)?.seq ?? 0 };
        }
        return { events: [], hasMore: false, lastSeq: events.at(-1)?.seq ?? 0 };
      }
      case "_acpmux/draft_get":
        return { draft: "" };
      case "_acpmux/draft_set":
        return {};
      default:
        return null;
    }
  };

  type Box = { top: number; height: number };
  type Frame = {
    t: number;
    copyShown: boolean;
    rootHidden: boolean;
    rows: { id: string; top: number }[];
    composer: Box | null;
    dockBox: Box | null;
    /// What the dock draws: "retry" (the auto-resume line), "queue" (a queued prompt), joined by ",".
    dock: string;
  };
  type TestWindow = {
    __frames: { frames: Frame[]; latestAt: number; changedAt: number; done: boolean; stop: () => void };
    __cmuxChatSnapshotMiss?: string;
    captureSnapshot: (doc: Document, theme: string) => ChatSnapshot | undefined;
    captureMiss: () => string;
  };

  /// The host actions the page asks (the kept tail, no reading place), and the app's bridge transport
  /// (the page asks the host for a socket; this process opens it). Runs in the page.
  function installHost({ tail }: { tail: unknown }) {
    type Own = { ok: true; value: unknown } | { ok: false; code: string; message: string };
    let webkit: unknown;
    Object.defineProperty(window, "webkit", {
      configurable: true,
      get: () => webkit,
      set: (next) => {
        for (const name of ["agentSession", "cmuxPage"]) {
          const handler = next?.messageHandlers?.[name];
          if (!handler) continue;
          const post = handler.postMessage.bind(handler);
          const envelope = name === "cmuxPage";
          handler.postMessage = async (request: {
            t?: string;
            id?: unknown;
            method?: string;
            op?: string;
            params?: Record<string, unknown>;
          }) => {
            if (envelope && request.t !== "call") return post(request);
            const method = (request.method ?? request.op ?? "").replace(/^cmux\.agent\./, "");
            if (["transport.open", "transport.send", "transport.close"].includes(method)) {
              const call = (window as unknown as { __testTransport: (m: string, p: unknown) => Promise<Own> })
                .__testTransport;
              const reply = await call(method, request.params ?? {});
              if (envelope)
                return reply.ok
                  ? { t: "ok", id: request.id, value: reply.value }
                  : {
                      t: "err",
                      id: request.id,
                      code: reply.code,
                      message: reply.message,
                      details: { origin: "native" },
                    };
              return reply.ok
                ? reply
                : { ok: false, error: { code: reply.code, message: reply.message, origin: "native" } };
            }
            if (!["ready", "handshake"].includes(method)) return post(request);
            const reply = (await post(request)) as { ok?: boolean; t?: string; value?: Record<string, unknown> };
            if ((reply?.ok || reply?.t === "ok") && reply.value) {
              const { endpoint: _endpoint, token: _token, ...value } = reply.value;
              return { ...reply, value: { ...value, transport: "acpmux-bridge" } };
            }
            return reply;
          };
        }
        webkit = next;
      },
    });
    const served: Record<string, (params: Record<string, unknown>) => Promise<unknown>> = {
      "chat.tail.get": async () => {
        // A slowed, deterministic load (the proof sets __proofTailHoldMs): the live chat has nothing to draw until
        // the kept tail answers, so the relaunch copy stays up that long on every run.
        const hold = (window as unknown as { __proofTailHoldMs?: number }).__proofTailHoldMs ?? 0;
        if (hold) await new Promise((resolve) => setTimeout(resolve, hold));
        return tail === null ? null : structuredClone(tail);
      },
      "chat.scrollAnchor.get": async () => null,
    };
    let current: Record<string, unknown> = { ...served };
    Object.defineProperty(window, "cmuxAcpmuxActions", {
      configurable: true,
      get: () => current,
      set: (next: unknown) => {
        current = next && typeof next === "object" ? (next as Record<string, unknown>) : {};
        for (const [method, run] of Object.entries(served)) if (!(method in current)) current[method] = run;
      },
    });
  }

  /// Every painted frame until `windowMs` from navigation: the copy's shadow root while it shows,
  /// else the live page. Runs in the page.
  function recordFrames({
    windowMs,
    settledDock,
    quietMs,
    latest,
    hostTag,
    rowSelector,
  }: {
    windowMs: number;
    settledDock?: string;
    quietMs: number;
    latest: string;
    hostTag: string;
    rowSelector: string;
  }) {
    let stopped = false;
    const recording = {
      frames: [] as unknown[],
      latestAt: 0,
      changedAt: 0,
      done: false,
      stop: () => {
        stopped = true;
        recording.done = true;
      },
    };
    (window as unknown as { __frames: typeof recording }).__frames = recording;
    let signature = "";
    const shownIn = (scope: ParentNode, selector: string) =>
      Array.from(scope.querySelectorAll<HTMLElement>(selector)).some(
        (element) => element.getBoundingClientRect().height > 0,
      );
    window.cmuxAfterPaint(() => {
      if (stopped) return false;
      const drawn = document.querySelector<HTMLElement>(hostTag);
      const host = drawn && drawn.style.visibility !== "hidden" ? drawn : null;
      const scope: ParentNode = host?.shadowRoot ?? document;
      const rootHidden = !host && document.getElementById("root")?.style.opacity === "0";
      const view = rootHidden ? undefined : scope.querySelector<HTMLElement>(".acpmux-scroll")?.getBoundingClientRect();
      const rows: { id: string; top: number; text: string }[] = [];
      if (view)
        for (const row of Array.from(scope.querySelectorAll<HTMLElement>(rowSelector))) {
          const box = row.getBoundingClientRect();
          if (box.height <= 0 || box.bottom <= view.top || box.top >= view.bottom) continue;
          if (Number(getComputedStyle(row).opacity) === 0) continue;
          rows.push({ id: row.dataset.rowId ?? "", top: box.top, text: row.textContent ?? "" });
        }
      rows.sort((a, b) => a.top - b.top);
      const composerElement = rootHidden
        ? undefined
        : Array.from(scope.querySelectorAll<HTMLElement>(".acpmux-composer-box")).find(
            (element) => element.getBoundingClientRect().height > 0,
          );
      const box = composerElement?.getBoundingClientRect();
      const dockRect = rootHidden
        ? undefined
        : scope.querySelector<HTMLElement>(".acpmux-dock")?.getBoundingClientRect();
      const dock = rootHidden
        ? ""
        : [shownIn(scope, '[data-auto-resume="waiting"]') && "retry", shownIn(scope, ".acpmux-queued-text") && "queue"]
            .filter(Boolean)
            .join(",");
      if (!recording.latestAt && rows.some((row) => row.text.includes(latest))) recording.latestAt = performance.now();
      const frame = {
        t: performance.now(),
        copyShown: !!host,
        rootHidden,
        rows: rows.map(({ id, top }) => ({ id, top })),
        composer: box ? { top: box.top, height: box.height } : null,
        dockBox: dockRect ? { top: dockRect.top, height: dockRect.height } : null,
        dock,
      };
      recording.frames.push(frame);
      const next = JSON.stringify([
        frame.rows.map((row) => [row.id, Math.round(row.top)]),
        box && [Math.round(box.top), Math.round(box.height)],
        dock,
      ]);
      if (next !== signature) {
        signature = next;
        recording.changedAt = frame.t;
      }
      // The retry notice can arrive after the minimum recording window. Keep measuring
      // through its arrival and the quiet frames that follow it.
      if (
        frame.t >= windowMs &&
        (settledDock === undefined ||
          (!frame.copyShown &&
            !frame.rootHidden &&
            !!box &&
            dock === settledDock &&
            frame.t - recording.changedAt >= quietMs))
      ) {
        recording.stop();
        return false;
      }
      return true;
    });
  }

  let browser: Browser | undefined;
  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let statics: ReturnType<typeof Bun.serve> | undefined;
  const scratch: string[] = [];
  let downUntil = 0;
  let servedCopy: ChatSnapshot | null = null;
  let url = "";
  let captureScript = "";

  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        if (Date.now() < downUntil) return new Response("acpmux is restarting", { status: 503 });
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, unknown> };
          if (message.id === undefined) return;
          try {
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params) }));
          } catch {
            // Closed: the page asks again on its next socket.
          }
        },
      },
    });
    const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "composer-draft-swap-"));
    const work = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "composer-draft-swap-work-"));
    scratch.push(out, work);
    const { build } = await import("vite");
    await build({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      build: { outDir: out, emptyOutDir: true },
      logLevel: "error",
    });
    const bundle = async (entry: string): Promise<string> => {
      const built = await Bun.build({ entrypoints: [entry], format: "iife", target: "browser" });
      if (!built.success) throw new Error(built.logs.map(String).join("\n"));
      return await built.outputs[0]!.text();
    };
    const bootScript = await bundle(path.join(chatSnapshotSource, "boot.ts"));
    const captureEntry = path.join(work, "capture-entry.ts");
    fs.writeFileSync(
      captureEntry,
      `import { captureMiss, captureSnapshot } from ${JSON.stringify(path.join(chatSnapshotSource, "capture.ts"))};\n` +
        "Object.assign(globalThis, { captureMiss, captureSnapshot });\n",
    );
    captureScript = await bundle(captureEntry);
    // The page as the app serves it (build-agent-pane-web.sh), as bench/first-load-after-restart.bench.ts builds it.
    let index = fs.readFileSync(path.join(out, "index.html"), "utf8");
    const linked: string[] = [];
    index = index.replace(/<link\b[^>]*\brel="stylesheet"[^>]*>/g, (tag) => {
      const href = /\bhref="([^"]+)"/.exec(tag)?.[1];
      if (href) linked.push(href.replace(/^\.?\//, ""));
      return "";
    });
    const assets = fs.existsSync(path.join(out, "assets")) ? fs.readdirSync(path.join(out, "assets")) : [];
    const sheets = [
      ...linked,
      ...assets
        .filter((name) => name.endsWith(".css"))
        .map((name) => `assets/${name}`)
        .filter((name) => !linked.includes(name))
        .sort(),
    ];
    if (sheets.length === 0) throw new Error("the pane build has no stylesheet");
    const css = sheets
      .map((sheet) =>
        fs
          .readFileSync(path.join(out, sheet), "utf8")
          .replace(
            /url\((["']?)(?![a-z]+:|\/|#)([^"')]+)\1\)/gi,
            (_match, quote: string, file: string) =>
              `url(${quote}/${path.posix.join(path.posix.dirname(sheet), file)}${quote})`,
          ),
      )
      .join("\n");
    fs.writeFileSync(path.join(out, "pane.css"), css);
    fs.writeFileSync(path.join(out, "pane-copy.css"), snapshotCss(css));
    const placeholders = sheets.map((sheet) => `<link rel="stylesheet" media="not all" href="/${sheet}">`).join("\n");
    index = index.replace(
      "</head>",
      () =>
        `<link rel="stylesheet" id="${PAGE_STYLE_ID}" href="/pane.css" data-copy="pane-copy.css">\n${placeholders}\n</head>`,
    );
    const ROOT = /<main id="root"><\/main>/;
    if (!ROOT.test(index)) throw new Error('the pane build has no <main id="root"></main>');
    index = index.replace(
      ROOT,
      () =>
        '<main id="root"></main>\n<script async src="/__snapshot/chat.js"></script>\n<script src="/chat-snapshot.js"></script>',
    );
    const script = (body: string) =>
      new Response(body, { headers: { "Content-Type": "text/javascript", "Cache-Control": "no-store" } });
    statics = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        const pathname = new URL(request.url).pathname;
        if (pathname === "/" || pathname === "/index.html")
          return new Response(index, { headers: { "Content-Type": "text/html", "Cache-Control": "no-store" } });
        if (pathname === "/__snapshot/chat.js")
          return script(
            `self.${SNAPSHOT_GLOBAL}=${JSON.stringify(servedCopy)};self.${SNAPSHOT_THEME_GLOBAL}=${JSON.stringify(THEME)};self.__cmuxRestoredChat=${JSON.stringify(PAPERCUT_CHAT)};self.dispatchEvent(new Event('cmux-restored-chat'));self.${SNAPSHOT_BOOT_GLOBAL}?.();`,
          );
        if (pathname === "/chat-snapshot.js") return script(bootScript);
        const file = Bun.file(path.join(out, pathname));
        return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
      },
    });
    url = `http://127.0.0.1:${statics.port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&session=${PAPERCUT_CHAT}`;
    browser = await chromium.launch({ headless: true });
  });

  afterAll(async () => {
    await browser?.close();
    await statics?.stop(true);
    await daemon?.stop(true);
    for (const dir of scratch) fs.rmSync(dir, { recursive: true, force: true });
  });

  /// The app host's side of the bridge (Swift AgentPaneTransport) for `page`.
  const serveBridge = async (page: Page) => {
    const sockets = new Map<number, WebSocket>();
    let next = 0;
    let delivery = Promise.resolve();
    const push = (event: { connection: number; frames?: string[]; closed?: { code: number; reason: string } }) => {
      delivery = delivery
        .then(() =>
          page.evaluate((pushed) => {
            (
              window as unknown as { cmuxAcpmuxTransport?: { receive(event: unknown): void } }
            ).cmuxAcpmuxTransport?.receive(pushed);
          }, event),
        )
        .catch(() => undefined);
    };
    page.on("close", () => {
      for (const socket of sockets.values()) socket.close();
      sockets.clear();
    });
    await page.exposeFunction("__testTransport", async (method: string, params: Record<string, unknown>) => {
      if (method === "transport.open") {
        const connection = (next += 1);
        const socket = new WebSocket(`ws://127.0.0.1:${daemon!.port}/`);
        const opened = await new Promise<boolean>((resolve) => {
          socket.addEventListener("open", () => resolve(true), { once: true });
          socket.addEventListener("error", () => resolve(false), { once: true });
          socket.addEventListener("close", () => resolve(false), { once: true });
        });
        if (!opened) return { ok: false, code: "transport.connect_failed", message: "acpmux refused the socket" };
        sockets.set(connection, socket);
        socket.addEventListener("message", (event) => push({ connection, frames: [String(event.data)] }));
        socket.addEventListener("close", (event) => {
          if (!sockets.delete(connection)) return;
          push({ connection, closed: { code: event.code, reason: event.reason } });
        });
        return { ok: true, value: { connection } };
      }
      const socket = sockets.get(Number(params.connection));
      if (method === "transport.send") {
        if (!socket) return { ok: false, code: "transport.closed", message: "closed" };
        for (const frame of (params.frames as string[] | undefined) ?? []) socket.send(frame);
        return { ok: true, value: null };
      }
      sockets.delete(Number(params.connection));
      socket?.close();
      return { ok: true, value: null };
    });
  };

  const prepare = async (page: Page, tail: unknown, windowMs: number, settledDock?: string) => {
    await installPaintedFrames(page);
    await serveBridge(page);
    await page.addInitScript(installHost, { tail });
    await page.addInitScript(recordFrames, {
      windowMs,
      settledDock,
      quietMs: SETTLE_QUIET_MS,
      latest: `Answer ${turns}:`,
      hostTag: SNAPSHOT_HOST_TAG,
      rowSelector: TRANSCRIPT_ROW,
    });
  };

  /// The load before the restart: acpmux up, the chat open with its draft, settled, and its copy
  /// written as the page writes it. Returns the copy and the context's storage (its draft cache).
  const warm = async (): Promise<{
    copy: ChatSnapshot;
    storage: Awaited<ReturnType<BrowserContext["storageState"]>>;
  }> => {
    servedCopy = null;
    downUntil = 0;
    const context = await browser!.newContext({ viewport: VIEWPORT });
    try {
      const page = await context.newPage();
      await prepare(page, null, 120_000);
      await page.goto(url);
      await page.waitForFunction(
        ({ quietMs, want }) => {
          const recording = (window as unknown as TestWindow).__frames;
          const frame = recording.frames.at(-1);
          return (
            recording.latestAt > 0 &&
            !!frame &&
            (!want || frame.dock.includes(want)) &&
            performance.now() - Math.max(recording.latestAt, recording.changedAt) > quietMs
          );
        },
        { quietMs: SETTLE_QUIET_MS, want: scenario.warmDock },
        { timeout: 120_000, polling: 100 },
      );
      await page.addScriptTag({ content: captureScript });
      const written = await page.evaluate((theme) => {
        const w = window as unknown as TestWindow;
        w.__frames.stop();
        const snapshot = w.captureSnapshot(document, theme);
        return { snapshot: snapshot ?? null, miss: snapshot ? "" : w.captureMiss() };
      }, THEME);
      if (!written.snapshot) throw new Error(`the settled page wrote no copy: ${written.miss}`);
      return { copy: written.snapshot, storage: await context.storageState() };
    } finally {
      await context.close();
    }
  };
  /// Every painted frame: each scroll rail that shows and its ticks, the copy's (its shadow root) and the
  /// live page's (only while the root is not held at opacity 0 under the copy). Runs in the page.
  function recordRails({ hostTag }: { hostTag: string }) {
    type Rail = { from: "copy" | "live"; left: number; top: number; height: number; ticks: number; tickTops: number[] };
    const rails: { t: number; copyShown: boolean; rails: Rail[] }[] = [];
    (window as unknown as { __rails: typeof rails }).__rails = rails;
    const read = (scope: ParentNode, from: Rail["from"]): Rail[] =>
      Array.from(scope.querySelectorAll<HTMLElement>(".acpmux-minimap__rail"))
        .map((rail) => {
          const box = rail.getBoundingClientRect();
          const ticks = Array.from(rail.querySelectorAll<HTMLElement>(".acpmux-minimap__tick"))
            .map((tick) => tick.getBoundingClientRect())
            .filter((tick) => tick.height > 0 && tick.bottom > 0 && tick.top < innerHeight);
          return {
            from,
            left: Math.round(box.left),
            top: Math.round(box.top),
            height: Math.round(box.height),
            ticks: ticks.length,
            tickTops: ticks.map((tick) => Math.round(tick.top)),
          };
        })
        .filter((rail) => rail.height > 0 || rail.ticks > 0);
    window.cmuxAfterPaint(() => {
      const host = document.querySelector<HTMLElement>(hostTag);
      const shown = !!host && host.style.visibility !== "hidden" && host.style.opacity !== "0";
      const rootHidden = document.getElementById("root")?.style.opacity === "0";
      rails.push({
        t: Math.round(performance.now()),
        copyShown: shown,
        rails: [
          ...(shown && host?.shadowRoot ? read(host.shadowRoot, "copy") : []),
          ...(rootHidden ? [] : read(document, "live")),
        ],
      });
      return rails.length < 2400;
    });
    // The label on screen: which build and which state, above the copy's layer.
    addEventListener("DOMContentLoaded", () => {
      const label = document.createElement("div");
      label.id = "proof-label";
      label.style.cssText =
        "position:fixed;right:12px;top:8px;z-index:2147483647;font:600 15px/1.3 -apple-system,system-ui,sans-serif;" +
        "padding:6px 10px;border-radius:6px;background:#000c;color:#fff;pointer-events:none;white-space:pre";
      document.documentElement.appendChild(label);
      const tick = () => {
        const host = document.querySelector<HTMLElement>(hostTag);
        const loading = !!host && host.style.opacity !== "0";
        label.textContent = `${(window as unknown as { __proofBuild?: string }).__proofBuild ?? ""}\n${
          loading ? "LOADING: relaunch copy shown" : "LOADED: live chat"
        }`;
        label.style.background = loading ? "#a40c" : "#060c";
        requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
    });
  }

  test("relaunch copy, loading then loaded: which scroll rails draw", async () => {
    const build = process.env.CMUX_PROOF_BUILD ?? "this build";
    turns = WARM_TURNS;
    use(scenario);
    const { copy } = await warm();
    // The chat grew while the app was closed: the live history has more prompts than the copy shows.
    turns = LIVE_TURNS;
    use(scenario);
    servedCopy = copy;
    const videoDir = path.join(proofOut, "video-raw");
    const context = await browser!.newContext({
      viewport: VIEWPORT,
      recordVideo: { dir: videoDir, size: VIEWPORT },
    });
    const page = await context.newPage();
    await page.addInitScript((name) => ((window as unknown as { __proofBuild?: string }).__proofBuild = name), build);
    await page.addInitScript((hold) => ((window as unknown as { __proofTailHoldMs?: number }).__proofTailHoldMs = hold), TAIL_HOLD_MS);
    await prepare(page, keptTail(), RECORD_MS, "");
    await page.addInitScript(recordRails, { hostTag: SNAPSHOT_HOST_TAG });
    downUntil = Date.now() + DOWN_MS;
    await page.goto(url, { waitUntil: "commit" });
    // Loading: the copy is up, acpmux still refusing.
    await page.waitForFunction(
      (tag) => {
        const host = document.querySelector<HTMLElement>(tag);
        return !!host && host.style.opacity !== "0";
      },
      SNAPSHOT_HOST_TAG,
      { timeout: 30_000, polling: "raf" },
    );
    // fixed-wait: the copy has painted its first frames.
    await page.waitForTimeout(1500);
    await page.screenshot({ path: path.join(proofOut, "loading.png") });
    // Loaded: the live page swapped in and settled.
    await page.waitForFunction((tag) => !document.querySelector(tag), SNAPSHOT_HOST_TAG, {
      timeout: 60_000,
      polling: "raf",
    });
    // fixed-wait: the live rail's ticks draw the frame after its first paint; let it rest on video.
    await page.waitForTimeout(2500);
    await page.screenshot({ path: path.join(proofOut, "loaded.png") });
    const rails = await page.evaluate(() => (window as unknown as { __rails: unknown[] }).__rails);
    downUntil = 0;
    servedCopy = null;
    const video = page.video();
    await context.close();
    if (video) fs.renameSync(await video.path(), path.join(proofOut, "relaunch.webm"));
    fs.writeFileSync(path.join(proofOut, "frames.json"), JSON.stringify(rails));
    type Rail = { from: string; ticks: number; left: number };
    type F = { t: number; copyShown: boolean; rails: Rail[] };
    const frames = rails as F[];
    const summary = {
      build,
      frames: frames.length,
      copyFrames: frames.filter((f) => f.copyShown).length,
      copyFramesWithCopyRail: frames.filter((f) => f.rails.some((r) => r.from === "copy" && r.ticks > 0)).length,
      maxCopyTicks: Math.max(0, ...frames.flatMap((f) => f.rails.filter((r) => r.from === "copy").map((r) => r.ticks))),
      maxLiveTicks: Math.max(0, ...frames.flatMap((f) => f.rails.filter((r) => r.from === "live").map((r) => r.ticks))),
      framesWithTwoRails: frames.filter((f) => f.rails.filter((r) => r.ticks > 0).length > 1).length,
      tickCountChanges: frames.reduce(
        (acc, f, i) =>
          i > 0 && f.rails.reduce((n, r) => n + r.ticks, 0) !== frames[i - 1]!.rails.reduce((n, r) => n + r.ticks, 0)
            ? acc + 1
            : acc,
        0,
      ),
      warmTurns: WARM_TURNS,
      liveTurns: LIVE_TURNS,
    };
    fs.writeFileSync(path.join(proofOut, "summary.json"), JSON.stringify(summary, null, 1));
    console.log(`RELAUNCH_RAIL_PROOF ${JSON.stringify(summary)}`);
    expect(frames.length).toBeGreaterThan(10);
  });
});
