// l10n-allow-file: test fixture prompts, not shipped UI.
// cmux-web-test-timeout: 300
// The real agent pane in WebKit with the acpmux queue and transcript records sent over JSON-RPC.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { webkit, type Browser, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { parseAnnotatedPrompt, withAnnotations } from "../src/agent-session/acpmux/annotations/annotationModel";

await requireBrowserLane("agent-pane-queue-collapse.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await webkit.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-queue-collapse: skipping (run `bunx playwright install webkit`)");
    describe.skip("queue collapse", () => test("webkit", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const SESSION = "queue-collapse-session";
  const turn = {
    turnId: "turn-1",
    promptId: "p-turn",
    startedAt: Date.now(),
    prompt: "Refactor the parser",
  };
  const PROMPTS = ["one", "two", "three", "four", "five", "six"];
  const preview = (text: string) => {
    const line = text.trim().replace(/\s+/g, " ");
    return line.length > 200 ? `${line.slice(0, 200)}…` : line;
  };
  let harness = "codex";
  let queue: {
    promptId: string;
    prompt: string;
    client?: string;
    provenance?: {
      kind: string;
      subagentId: string;
      agentId: string;
      attempt: number;
      name?: string;
    };
  }[] = [];
  const summary = () => ({
    sessionId: SESSION,
    cwd: "/home/dev/api",
    title: "Refactor the parser",
    harness,
    status: "running",
    steering: harness !== "gemini",
    queuePaused: false,
    queued: queue.length,
    // As acpmux lists it: no provenance, a resume named in `subagentRetry`.
    queue: queue.map(({ provenance, ...listed }) => ({
      ...listed,
      prompt: preview(listed.prompt),
      subagentRetry: provenance ? { agentId: provenance.agentId, name: provenance.name ?? null, error: null } : null,
    })),
    turn,
    updatedAt: Date.now(),
  });
  const opening = [
    {
      sessionId: SESSION,
      seq: 1,
      at: Date.now(),
      dir: "mux",
      kind: "user_message",
      msg: { text: turn.prompt, promptId: "p-turn", turnId: "turn-1" },
    },
  ];
  let seq = opening.length;
  /// The `queued` record of each prompt acpmux sent with a provenance (its resume of a failed
  /// subagent), which the attach replays as acpmux does; the listing names no provenance.
  const queuedRecords = () =>
    queue
      .filter((q) => q.provenance)
      .map((q, i) => ({
        sessionId: SESSION,
        seq: opening.length + 1 + i,
        at: Date.now(),
        dir: "mux",
        kind: "queued",
        msg: {
          text: q.prompt,
          promptId: q.promptId,
          client: q.client,
          _meta: { provenance: q.provenance },
        },
      }));
  const edits: Record<string, any>[] = [];

  type Socket = { send(data: string): void };
  const event = (ws: Socket, kind: string, msg: Record<string, unknown>) =>
    ws.send(
      JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/event",
        params: { sessionId: SESSION, seq: ++seq, at: Date.now(), dir: "mux", kind, msg },
      }),
    );

  /// acpmux's answer, and the records every client hears.
  function answer(ws: Socket, method: string, params: Record<string, any>): unknown {
    switch (method) {
      case "initialize":
        return {
          protocolVersion: 1,
          _meta: { acpmux: { origin: "local", extensions: [], features: ["queueGet"] } },
        };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach":
        return { session: summary(), lastSeq: seq, events: [...opening, ...queuedRecords()] };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: seq };
      case "_acpmux/queue_get": {
        const entry = queue.find((q) => q.promptId === params.promptId);
        return (
          entry && {
            promptId: entry.promptId,
            text: entry.prompt,
            revision: 0,
            awaitingOwner: false,
          }
        );
      }
      case "_acpmux/queue_edit": {
        edits.push({ ...params });
        delete edits.at(-1)!.sessionId;
        const entry = queue.find((q) => q.promptId === params.promptId);
        if (!entry) return { ok: false };
        if (params.op === "move") {
          queue = queue.filter((q) => q !== entry);
          queue.splice(params.index, 0, entry);
          event(ws, "queue_order", {
            promptId: entry.promptId,
            order: queue.map((q) => q.promptId),
          });
        } else if (params.op === "update") {
          entry.prompt = String(params.text);
          event(ws, "queue_updated", { promptId: entry.promptId, text: entry.prompt });
        } else if (params.op === "steer") {
          queue = queue.filter((q) => q !== entry);
          event(ws, "dequeued", { promptId: entry.promptId });
          event(ws, "user_message", {
            text: entry.prompt,
            promptId: entry.promptId,
            turnId: "turn-2",
          });
        }
        return {
          ok: true,
          ...(params.op === "steer" ? { sent: harness === "gemini" ? "interrupt" : "steer" } : {}),
        };
      }
      case "_acpmux/queue_remove": {
        edits.push({ op: "remove", promptId: params.promptId });
        const before = queue.length;
        queue = queue.filter((q) => q.promptId !== params.promptId);
        if (queue.length === before) return { removed: false };
        event(ws, "queue_removed", { promptId: params.promptId });
        return { removed: true };
      }
      default:
        return null;
    }
  }

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  /// The page's socket, for a record acpmux sends on its own (a prompt drained from the queue).
  let lastSocket: Socket | undefined;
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
        message(ws, raw) {
          lastSocket = ws;
          const message = JSON.parse(String(raw)) as {
            id?: number;
            method: string;
            params?: Record<string, any>;
          };
          // A prompt behind the running turn: acpmux records it queued and answers when its turn ends.
          if (message.method === "session/prompt") {
            const text = (message.params?.prompt ?? []).map((block: { text?: string }) => block.text ?? "").join("");
            const promptId = message.params?._meta?.acpmux?.promptId ?? `q-${queue.length + 1}`;
            queue.push({ promptId, prompt: text });
            event(ws, "queued", { text, promptId });
            return;
          }
          const result = answer(ws, message.method, message.params ?? {});
          if (message.id !== undefined) ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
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
    browser = await webkit.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  async function openChat(prompts: string[], modelHarness = "codex"): Promise<Page> {
    harness = modelHarness;
    // acpmux's own resume of a failed subagent: its client, and the provenance its record carries.
    queue = prompts.map((prompt, i) => ({
      promptId: `q-${i + 1}`,
      prompt,
      ...(prompt.startsWith("Your subagent ")
        ? {
            client: "acpmux",
            provenance: {
              kind: "subagent_retry",
              subagentId: "s/1",
              agentId: "af0cbece62b15d0e1",
              attempt: 1,
              name: "Cap context cost",
            },
          }
        : {}),
    }));
    seq = opening.length + queuedRecords().length;
    edits.length = 0;
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await installPaintedFrames(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}`);
    await page.locator('.acpmux-queued[data-prompt-id="q-1"]').waitFor();
    return page;
  }

  const pending = (page: Page, id: string) => page.locator(`.acpmux-transcript-queue [data-prompt-id="${id}"]`);
  const pendingIds = (page: Page) =>
    page
      .locator(".acpmux-transcript-queue .acpmux-queued")
      .evaluateAll((rows) => rows.map((row) => (row as HTMLElement).dataset.promptId));

  test("every pending prompt appears in transcript order with its full text", async () => {
    const long = "a prompt that wraps across many lines\n".repeat(22).trimEnd();
    const page = await openChat([long, ...PROMPTS.slice(1)]);
    const list = page.locator(".acpmux-scroll .acpmux-transcript-queue");
    await list.waitFor();
    expect(await pendingIds(page)).toEqual(PROMPTS.map((_, index) => `q-${index + 1}`));
    expect(await page.locator(".acpmux-composer .acpmux-queued, .acpmux-queue-fold").count()).toBe(0);
    const text = pending(page, "q-1").locator(".acpmux-queued-text");
    await page.waitForFunction((expected) => {
      return (
        document.querySelector('.acpmux-transcript-queue [data-prompt-id="q-1"] .acpmux-queued-text')?.textContent ===
        expected
      );
    }, long);
    expect(await text.textContent()).toBe(long);
    expect(await text.evaluate((el) => el.clientHeight)).toBeGreaterThan(45);
    expect(await pending(page, "q-1").locator(".acpmux-queued-status").textContent()).toBe("Queued");
    await page.close();
  });

  test("the prompt is visible in the painted frame in which the composer clears", async () => {
    const page = await openChat(["one"]);
    await page.evaluate(() => {
      (window as { cmuxDevPersistMs?: number }).cmuxDevPersistMs = 400;
    });
    await page.locator(".acpmux-composer-prompt").click();
    await page.keyboard.type("queued immediately");
    await page.evaluate(() => {
      const frames: { draft: boolean; transcript: boolean }[] = [];
      (window as { queueFrames?: typeof frames }).queueFrames = frames;
      const sample = () => {
        const field = document.querySelector<HTMLElement>(".acpmux-composer-prompt");
        const list = document.querySelector(".acpmux-scroll .acpmux-transcript-queue");
        frames.push({
          draft: field?.innerText.includes("queued immediately") ?? false,
          transcript: list?.textContent?.includes("queued immediately") ?? false,
        });
      };
      sample();
      window.cmuxAfterPaint(() => {
        sample();
        return frames.length < 40;
      });
    });
    await page.keyboard.press("Meta+Enter");
    await page.waitForFunction(() => ((window as { queueFrames?: unknown[] }).queueFrames?.length ?? 0) >= 40);
    const frames = await page.evaluate(
      () => (window as { queueFrames?: { draft: boolean; transcript: boolean }[] }).queueFrames!,
    );
    const cleared = frames.findIndex((frame) => !frame.draft);
    expect(cleared).toBeGreaterThan(0);
    expect(frames.slice(cleared).every((frame) => frame.transcript)).toBe(true);
    await page.close();
  });

  test("an annotation-only Gemini prompt shows its note and keeps it through edit and Stop & send", async () => {
    const annotations = [
      {
        id: "note-1",
        text: "Selected reply",
        annotation: "Please clarify this sentence.",
        source: { messageId: "assistant-1", startOffset: 0, endOffset: 14 },
      },
    ];
    const page = await openChat([withAnnotations("", annotations)], "gemini");
    const row = pending(page, "q-1");
    const chip = row.getByRole("button", { name: "1 annotation" });
    await chip.click();
    await page.getByText("Please clarify this sentence.", { exact: true }).waitFor();
    await page.keyboard.press("Escape");

    await row.locator(".acpmux-queued-status").click({ button: "right" });
    await page.getByRole("menuitem", { name: "Edit message" }).click();
    const editor = row.locator("textarea");
    await editor.waitFor();
    expect(await editor.inputValue()).toBe("");
    await editor.fill("Add an example");
    await editor.press("Enter");
    await row.getByText("Add an example", { exact: true }).waitFor();
    expect(parseAnnotatedPrompt(edits[0]?.text)).toMatchObject({
      request: "Add an example",
      annotations,
    });

    await row.hover();
    await row.getByRole("button", { name: "Stop & send" }).click();
    await row.waitFor({ state: "detached" });
    const sent = page.locator(".acpmux-scroll .cv-user", { hasText: "Add an example" });
    await sent.waitFor();
    expect(await sent.count()).toBe(1);
    expect(await sent.getByRole("button", { name: "1 annotation" }).count()).toBe(1);
    expect(edits.at(-1)).toEqual({ op: "steer", promptId: "q-1" });
    await page.close();
  });

  test("a prompt that arrives before dequeue appears once and the remaining controls use queue order", async () => {
    const page = await openChat(["first pending", "second pending", "third pending"]);
    // The daemon has started the prompt. Deliver its sent record before the dequeue record.
    queue = queue.filter((entry) => entry.promptId !== "q-1");
    event(lastSocket!, "user_message", {
      text: "first pending",
      promptId: "q-1",
      turnId: "turn-2",
    });
    await page.locator(".acpmux-scroll .cv-user", { hasText: "first pending" }).waitFor();
    await pending(page, "q-1").waitFor({ state: "detached" });

    await pending(page, "q-3").focus();
    await page.keyboard.press("Alt+ArrowUp");
    await page.waitForFunction(
      () =>
        document.querySelector(".acpmux-transcript-queue [data-prompt-id]")?.getAttribute("data-prompt-id") === "q-3",
    );
    expect(edits).toEqual([{ op: "move", promptId: "q-3", index: 0 }]);
    expect(await pendingIds(page)).toEqual(["q-3", "q-2"]);

    event(lastSocket!, "dequeued", { promptId: "q-1" });
    const remove = pending(page, "q-2");
    await remove.hover();
    await remove.getByRole("button", { name: "Delete" }).click();
    await remove.waitFor({ state: "detached" });
    expect(edits.at(-1)).toEqual({ op: "remove", promptId: "q-2" });
    expect(await page.locator(".acpmux-scroll .cv-user", { hasText: "first pending" }).count()).toBe(1);
    await page.close();
  });

  test("acpmux's subagent retries stay out of the person's pending prompts", async () => {
    const page = await openChat([
      "one",
      'Your subagent "Cap context cost" (agent id af0cbece62b15d0e1) failed on a transient upstream error (529 overloaded). Resume it with SendMessage to "af0cbece62b15d0e1".',
    ]);
    expect(await pendingIds(page)).toEqual(["q-1"]);
    await page.close();
  });
});
