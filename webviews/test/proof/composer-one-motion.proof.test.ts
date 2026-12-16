// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Proof media, not a gate: the composer growing and shrinking under a short reply, recorded as video, with
// each painted frame's reply-row and composer positions (manaflow-ai/cmux#81400; Leo, 2026-12-12: "adding and
// removing attachments need to get the memo that the layout moves as one, not multiple motions"; 2026-12-16: "you
// need to be able to set up loading/loaded states with history").
//
// composer-moves-as-one-browser.test.ts's harness: a chat with history, a short question and a short reply, so the
// transcript keeps empty room under the latest turn (his recording). Then three lines typed and taken back, and a
// picture pasted and removed, at a person's pace. A red guide line marks where the reply row rests: a row that
// rises with the composer and glides back down shows against it. frames.json holds every painted frame.
//
// Runs only with CMUX_PROOF_OUT set (a folder): video, stills, frames.json and a chart go there.
//   CMUX_BROWSER_TESTS=1 CMUX_PROOF_OUT=/tmp/proof bun test test/proof/composer-one-motion.proof.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { installPaintedFrames } from "../support/paintedFrames";
import { requireBrowserLane } from "../support/requireBrowserLane";
import { warmViteServer } from "../support/warmDevServer";

await requireBrowserLane("composer-one-motion.proof.test.ts", async () => {
  const proofOut = process.env.CMUX_PROOF_OUT;
  if (!proofOut) {
    describe.skip("composer one motion proof", () => test("needs CMUX_PROOF_OUT", () => {}));
    return;
  }
  fs.mkdirSync(proofOut, { recursive: true });
  setDefaultTimeout(540_000);
  const engines = Object.entries({ chromium });
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "../..");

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
    // A cold dev server (the before arm is a fresh worktree) can take past 30 s to serve the first page: its dep
    // optimizing pass. The recording starts after this, so a long wait costs nothing on screen.
    await page.getByText("History paragraph 13.").waitFor({ timeout: 180_000 });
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

  test("under a short reply: three lines and a picture, in and out", async () => {
    const build = process.env.CMUX_PROOF_BUILD ?? "this build";
    history();
    const viewport = { width: 900, height: 640 };
    const context = await browsers.get("chromium")!.newContext({
      viewport,
      recordVideo: { dir: path.join(proofOut, "video-raw"), size: viewport },
    });
    const page = await context.newPage();
    await installPaintedFrames(page);
    await openUnderShortReply(page, undefined);
    // The guide: where the short reply's row rests now, and the label.
    await page.evaluate((name) => {
      const reply = [...document.querySelectorAll<HTMLElement>("[data-row-id]")].find((row) =>
        row.textContent?.includes("Short answer."),
      );
      const top = reply?.getBoundingClientRect().top ?? 0;
      (window as unknown as { __replyId?: string }).__replyId = reply?.getAttribute("data-row-id") ?? "";
      const guide = document.createElement("div");
      guide.style.cssText = `position:fixed;left:0;right:0;top:${top}px;height:0;border-top:1px dashed #f33;z-index:2147483646;pointer-events:none`;
      document.documentElement.appendChild(guide);
      const label = document.createElement("div");
      label.id = "proof-label";
      label.style.cssText =
        "position:fixed;right:12px;top:8px;z-index:2147483647;font:600 15px/1.3 -apple-system,system-ui,sans-serif;" +
        "padding:6px 10px;border-radius:6px;background:#000c;color:#fff;pointer-events:none;white-space:pre";
      label.textContent = `${name}\nred line: where the reply row rests`;
      document.documentElement.appendChild(label);
      const say = (text: string) => (label.textContent = `${name}\n${text}`);
      (window as unknown as { __say: (text: string) => void }).__say = say;
      const frames: { t: number; reply?: number; composer?: number; step: string }[] = [];
      (window as unknown as { __frames: typeof frames }).__frames = frames;
      let step = "rest";
      (window as unknown as { __step: (s: string) => void }).__step = (s) => {
        step = s;
        say(s);
      };
      window.cmuxAfterPaint(() => {
        const row = document.querySelector<HTMLElement>(
          `[data-row-id="${(window as unknown as { __replyId: string }).__replyId}"]`,
        );
        const box = document.querySelector<HTMLElement>(".acpmux-composer-box");
        frames.push({
          t: Math.round(performance.now() * 10) / 10,
          reply: row ? Math.round(row.getBoundingClientRect().top * 10) / 10 : undefined,
          composer: box ? Math.round(box.getBoundingClientRect().top * 10) / 10 : undefined,
          step,
        });
        return frames.length < 6000;
      });
    }, build);
    const stepName = (name: string) =>
      page.evaluate((s) => (window as unknown as { __step: (s: string) => void }).__step(s), name);
    // fixed-wait: a still second on video before the first change.
    await page.waitForTimeout(1000);
    const shots: string[] = [];
    for (const [index, line] of ["One", "Two", "Three"].entries()) {
      await stepName(`line ${index + 2} added`);
      await page.keyboard.press("Shift+Enter");
      await page.keyboard.type(line, { delay: 5 });
      // fixed-wait: a person's pace between lines, long enough to see a glide back.
      await page.waitForTimeout(1200);
    }
    for (const [index, line] of ["Three", "Two", "One"].entries()) {
      await stepName(`line ${4 - index} removed`);
      for (let k = 0; k <= line.length; k++) await page.keyboard.press("Backspace");
      // fixed-wait: a person's pace between lines.
      await page.waitForTimeout(1200);
    }
    await stepName("picture attached");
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
    await page.waitForTimeout(1500);
    await page.screenshot({ path: path.join(proofOut, "attached.png") });
    shots.push("attached.png");
    await stepName("picture removed");
    const chip = page.locator(".acpmux-composer-box [data-inline-attachment]").first();
    await chip.hover();
    await chip.locator(".acpmux-attachment-remove").click();
    await page.waitForFunction(
      () => !document.querySelector(".acpmux-composer-box [data-inline-attachment]"),
      undefined,
      {
        timeout: 10_000,
      },
    );
    // fixed-wait: the removal's motion comes to rest.
    await page.waitForTimeout(1500);
    await stepName("done");
    const frames = await page.evaluate(() => (window as unknown as { __frames: unknown[] }).__frames);
    fs.writeFileSync(path.join(proofOut, "frames.json"), JSON.stringify(frames));
    // Per change: how far the reply row went the wrong way (rose then came back down), in px.
    type F = { t: number; reply?: number; composer?: number; step: string };
    const byStep = new Map<string, F[]>();
    for (const frame of frames as F[]) byStep.set(frame.step, [...(byStep.get(frame.step) ?? []), frame]);
    const changes = [...byStep].map(([step, list]) => {
      const tops = list.map((f) => f.reply).filter((v): v is number => v !== undefined);
      const start = tops[0] ?? 0;
      const end = tops.at(-1) ?? 0;
      const low = Math.min(...tops);
      const high = Math.max(...tops);
      // A row that ends where it started yet moved meanwhile went out and back: two motions.
      const outAndBack = Math.max(0, Math.min(start - low, end - low), Math.min(high - start, high - end));
      let reversals = 0;
      let last = 0;
      for (let i = 1; i < tops.length; i++) {
        const delta = tops[i]! - tops[i - 1]!;
        if (Math.abs(delta) < 0.5) continue;
        const sign = Math.sign(delta);
        if (last && sign !== last) reversals++;
        last = sign;
      }
      return {
        step,
        frames: list.length,
        start,
        end,
        low,
        high,
        outAndBack: Math.round(outAndBack * 10) / 10,
        reversals,
      };
    });
    // The chart: the reply row's top on every painted frame (y down, as on screen), each change marked.
    const all = frames as F[];
    const t0 = all[0]?.t ?? 0;
    const t1 = all.at(-1)?.t ?? 1;
    const values = all.flatMap((f) => (f.reply === undefined ? [] : [f.reply]));
    const lo = Math.min(...values) - 8;
    const hi = Math.max(...values) + 8;
    const W = 1200;
    const H = 360;
    const x = (t: number) => 40 + ((t - t0) / Math.max(1, t1 - t0)) * (W - 60);
    const y = (v: number) => 30 + ((v - lo) / Math.max(1, hi - lo)) * (H - 60);
    const pts = all
      .filter((f) => f.reply !== undefined)
      .map((f) => `${x(f.t).toFixed(1)},${y(f.reply!).toFixed(1)}`)
      .join(" ");
    const marks = [...byStep]
      .filter(([step]) => step !== "rest")
      .map(
        ([step, list]) =>
          `<line x1="${x(list[0]!.t)}" x2="${x(list[0]!.t)}" y1="20" y2="${H - 20}" stroke="#888" stroke-dasharray="3 3"/><text x="${x(list[0]!.t) + 3}" y="${H - 6}" font-size="11" fill="#ccc">${step}</text>`,
      )
      .join("");
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" style="background:#111;font-family:system-ui"><text x="40" y="18" fill="#fff" font-size="14">${build}: the reply row's top, every painted frame (down = lower on screen). One motion per change: a single step, no spike and return.</text>${marks}<polyline points="${pts}" fill="none" stroke="#4cf" stroke-width="2"/></svg>`;
    await page.close();
    const video = page.video();
    await context.close();
    if (video) fs.renameSync(await video.path(), path.join(proofOut, "composer.webm"));
    const chart = await browsers.get("chromium")!.newPage({ viewport: { width: W, height: H } });
    await chart.setContent(`<body style="margin:0;background:#111">${svg}</body>`);
    await chart.screenshot({ path: path.join(proofOut, "chart.png") });
    await chart.close();
    const summary = { build, changes };
    fs.writeFileSync(path.join(proofOut, "summary.json"), JSON.stringify(summary, null, 1));
    console.log(`COMPOSER_ONE_MOTION_PROOF ${JSON.stringify(summary)}`);
    expect(all.length).toBeGreaterThan(20);
  });
});
