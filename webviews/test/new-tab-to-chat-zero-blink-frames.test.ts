// l10n-allow-file: test fixture prompts and harness names, not shipped UI.
// Verifies zero blink, zero visibility:hidden flash (data-pending-scroll), zero DOM remount, and
// immediate optimistic prompt handoff across the full New Tab GUI -> Agent Chat submit transition
// in a real Chromium browser, including across slow session/new resolution (undefined -> sessionId).
// Optionally saves frame-by-frame PNG screenshots when CMUX_CAPTURE_DIR is set.
// Locally: CMUX_BROWSER_TESTS=1 bun test test/new-tab-to-chat-zero-blink-frames.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("new-tab-to-chat-zero-blink-frames.test.ts", async () => {
  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("new-tab-to-chat-zero-blink-frames: skipping (run `bunx playwright install chromium`)");
    describe.skip("new tab to chat zero blink frames", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const HOME = "/Users/you";
  const PROMPT = "Explain how zero-blink New Tab handoff works";
  const FRESH = "0190a000-0000-7000-8000-0000000000b2";
  const START_MS = 600;
  const claudeModels = [{ id: "claude-opus-5-5", name: "Claude Opus 5.5", shortName: "Opus 5.5", family: "Opus" }];
  const catalog = [{ id: "claude", name: "Claude Code", family: "claude", models: claudeModels }];

  function answer(method: string, params: Record<string, unknown>): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
      case "_acpmux/sessions":
        return { sessions: [] };
      case "_acpmux/harnesses":
        return {
          harnesses: { claude: { kind: "claude-stdio", family: "claude" } },
          families: { claude: ["claude"] },
          defaultHarness: "claude",
        };
      case "_acpmux/models":
        return { harnesses: [{ harness: "claude", kind: "claude-stdio", isDefault: true, models: claudeModels }] };
      case "_acpmux/start_mode":
        return {
          harness: "claude",
          modeId: "bypassPermissions",
          name: "Bypass permissions",
          level: "fullAccess",
          source: "default",
        };
      case "session/new":
        return { sessionId: FRESH };
      case "_acpmux/attach":
        if (String(params.sessionId) !== FRESH) return null;
        return {
          session: {
            sessionId: FRESH,
            cwd: HOME,
            title: "New chat",
            harness: "claude",
            family: "claude",
            model: "claude-opus-5-5",
            status: "idle",
            turnCount: 0,
            modes: {
              currentModeId: "bypassPermissions",
              availableModes: [{ id: "bypassPermissions", name: "Bypass permissions" }],
            },
          },
          lastSeq: 0,
          events: [],
        };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: 0 };
      case "session/prompt":
        return { stopReason: "end_turn" };
      default:
        return null;
    }
  }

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
        async message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, unknown> };
          if (message.id === undefined) return;
          // fixed-wait: simulate slow session/new so both pre-session and session-adoption frames paint
          if (message.method === "session/new") await Bun.sleep(START_MS);
          const result = answer(message.method, message.params ?? {});
          ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
          if (message.method === "session/prompt") {
            const now = Date.now();
            ws.send(
              JSON.stringify({
                jsonrpc: "2.0",
                method: "session/update",
                params: {
                  sessionId: FRESH,
                  seq: 1,
                  timestampMs: now,
                  update: {
                    sessionUpdate: "agent_message_chunk",
                    content: { type: "text", text: "The transition keeps the same surface and transcript mounted." },
                  },
                },
              }),
            );
          }
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    browser = await chromium.launch({ headless: true });
  });

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    void daemon?.stop(true);
  });

  type Frame = {
    at: number;
    newTab: boolean;
    pendingScroll: boolean;
    scrollerVisibility: string;
    promptPresent: boolean;
    promptVisible: boolean;
    promptNodeId: number | null;
    emptyHero: boolean;
  };
  type CaptureReport = {
    frames: Frame[];
    pendingScrollMutations: number;
    pendingScrollEvents: Array<{ at: number; inStage: boolean; newTab: boolean; cls: string }>;
    promptNodeRemounts: number;
  };

  test("New Tab prompt submit transitions to Agent Chat with zero blink, zero pending-scroll flash, and zero prompt remount", async () => {
    const captureDir = process.env.CMUX_CAPTURE_DIR;
    if (captureDir) fs.mkdirSync(captureDir, { recursive: true });

    const page = await browser!.newPage({ viewport: { width: 1000, height: 760 } });
    await installPaintedFrames(page);
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    const context = {
      kind: "agent",
      hotkeys: {},
      home: HOME,
      projects: [],
      host: "test-mac",
      template: "minimal",
      lastPicks: { global: { harness: "claude", model: "claude-opus-5-5" }, folders: [] },
    };
    await page.addInitScript(
      ({ endpoint, context, catalog }) => {
        const w = window as unknown as Record<string, unknown>;
        w.__cmuxNewTabContext = context;
        localStorage.setItem("cmux.acpmux.harnessCatalog.v1", JSON.stringify({ catalog, at: Date.now() - 60_000 }));
        const reply = (value: unknown) => Promise.resolve({ ok: true, value });
        w.webkit = {
          messageHandlers: {
            agentSession: {
              postMessage: (request: { method: string }) => {
                switch (request.method) {
                  case "ready":
                    return reply({
                      protocolVersion: 1,
                      transport: "acpmux-websocket",
                      endpoint,
                      token: "t",
                      newSession: true,
                      newTab: context,
                      machineName: "test-mac",
                    });
                  case "newTab.context":
                    return reply({ newTab: context });
                  case "project.list":
                    return reply({ projects: [] });
                  case "transport.gesture":
                    return reply({ ticket: "gesture" });
                  default:
                    return reply(null);
                }
              },
            },
          },
        };
      },
      { endpoint, context, catalog },
    );

    await page.goto(`http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}/`);
    const field = page.locator('.nt-field [contenteditable="true"]').first();
    await field.waitFor({ timeout: 30_000 });
    await page.waitForFunction(() => document.querySelector(".nt-composer")?.textContent?.includes("Opus"), null, {
      timeout: 30_000,
    });
    await field.fill(PROMPT);

    if (captureDir) {
      await page.screenshot({ path: path.join(captureDir, "t00_before_enter.png") });
    }

    const totalMs = START_MS + 900;
    await page.evaluate(
      ({ totalMs, prompt }) => {
        const frames: Frame[] = [];
        const nodeIds = new WeakMap<Element, number>();
        let nextNodeId = 1;
        let seenNodeId: number | null = null;
        let promptNodeRemounts = 0;
        let pendingScrollMutations = 0;
        const pendingScrollEvents: Array<{ at: number; inStage: boolean; newTab: boolean; cls: string }> = [];
        const startRef = { at: performance.now() };

        const origSetAttribute = Element.prototype.setAttribute;
        Element.prototype.setAttribute = function (name: string, value: string) {
          if (name === "data-pending-scroll") {
            const inStage = Boolean(this.closest(".acpmux-stage"));
            pendingScrollEvents.push({
              at: Math.round(performance.now() - startRef.at),
              inStage,
              newTab: Boolean(document.querySelector(".nt-composer")),
              cls: typeof this.className === "string" ? this.className : "",
            });
            if (inStage) pendingScrollMutations += 1;
          }
          return origSetAttribute.call(this, name, value);
        };
        const observer = new MutationObserver((records) => {
          for (const rec of records) {
            if (rec.type === "attributes" && rec.attributeName === "data-pending-scroll" && rec.oldValue === null) {
              // Counted by setAttribute spy above; keep observer active for DOM attribute consistency.
            }
          }
        });
        observer.observe(document.body, {
          subtree: true,
          attributes: true,
          attributeOldValue: true,
          attributeFilter: ["data-pending-scroll"],
        });

        const state = {
          frames,
          getReport: () => ({ frames, pendingScrollMutations, pendingScrollEvents, promptNodeRemounts }),
        };
        (window as unknown as { __zeroBlink: typeof state }).__zeroBlink = state;

        const start = performance.now();
        startRef.at = start;
        window.cmuxAfterPaint(() => {
          const newTab = Boolean(document.querySelector(".nt-composer"));
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
          const pendingScroll = Boolean(document.querySelector("[data-pending-scroll]"));
          const scrollerVisibility = scroller ? getComputedStyle(scroller).visibility : "none";
          const rows = [...document.querySelectorAll<HTMLElement>("[data-row-id]")];
          const promptRow = rows.find((el) => el.textContent?.includes(prompt)) ?? null;
          let promptNodeId: number | null = null;
          let promptVisible = false;
          if (promptRow) {
            let id = nodeIds.get(promptRow);
            if (id === undefined) {
              id = nextNodeId++;
              nodeIds.set(promptRow, id);
            }
            promptNodeId = id;
            if (seenNodeId !== null && seenNodeId !== id) promptNodeRemounts += 1;
            seenNodeId = id;
            const style = getComputedStyle(promptRow);
            const rect = promptRow.getBoundingClientRect();
            promptVisible =
              style.visibility !== "hidden" &&
              style.opacity !== "0" &&
              scrollerVisibility !== "hidden" &&
              rect.height > 0;
          }
          frames.push({
            at: performance.now() - start,
            newTab,
            pendingScroll,
            scrollerVisibility,
            promptPresent: Boolean(promptRow),
            promptVisible,
            promptNodeId,
            emptyHero: Boolean(document.querySelector(".acpmux-empty:not(.acpmux-unavailable)")),
          });
          if (performance.now() - start < totalMs) return true;
          observer.disconnect();
          Element.prototype.setAttribute = origSetAttribute;
          return false;
        });
      },
      { totalMs, prompt: PROMPT },
    );

    const tEnter = performance.now();
    await field.press("Enter");

    if (captureDir) {
      // Sample frame-by-frame screenshots every ~60-100ms across Enter -> session/new (~600ms) -> settle.
      const targets = [40, 120, 240, 420, 560, 615, 660, 740, 900, 1150];
      for (let i = 0; i < targets.length; i += 1) {
        await page.waitForFunction(
          (ms) => {
            const state = (window as unknown as { __zeroBlink: { frames: { at: number }[] } }).__zeroBlink;
            return state.frames.length > 0 && state.frames.at(-1)!.at >= ms;
          },
          targets[i]!,
          { timeout: totalMs + 30_000 },
        );
        const elapsed = Math.round(performance.now() - tEnter);
        await page.screenshot({
          path: path.join(captureDir, `t${String(i + 1).padStart(2, "0")}_${String(elapsed).padStart(4, "0")}ms.png`),
        });
      }
    }

    await page.waitForFunction(
      (ms) => {
        const state = (window as unknown as { __zeroBlink: { frames: { at: number }[] } }).__zeroBlink;
        return state.frames.length > 0 && state.frames.at(-1)!.at >= ms - 100;
      },
      totalMs,
      { timeout: totalMs + 30_000 },
    );
    const report = await page.evaluate(() =>
      (window as unknown as { __zeroBlink: { getReport: () => CaptureReport } }).__zeroBlink.getReport(),
    );
    await page.close();

    const chatFrames = report.frames.filter((f) => !f.newTab);
    const pendingScrollFrames = chatFrames.filter((f) => f.pendingScroll || f.scrollerVisibility === "hidden");
    const invisiblePromptFrames = chatFrames.filter((f) => !f.promptVisible);
    const heroFrames = chatFrames.filter((f) => f.emptyHero);

    const summary = {
      totalFrames: report.frames.length,
      chatFrames: chatFrames.length,
      pendingScrollMutations: report.pendingScrollMutations,
      pendingScrollEvents: report.pendingScrollEvents,
      pendingScrollFrames: pendingScrollFrames.length,
      invisiblePromptFrames: invisiblePromptFrames.length,
      promptNodeRemounts: report.promptNodeRemounts,
      heroFrames: heroFrames.length,
      samplePendingFrame: pendingScrollFrames[0] ?? null,
      sampleInvisibleFrame: invisiblePromptFrames[0] ?? null,
    };
    console.log("ZERO_BLINK_REPORT:", JSON.stringify(summary));
    if (captureDir) {
      fs.writeFileSync(path.join(captureDir, "report.json"), JSON.stringify({ summary, report }, null, 2));
    }

    expect(chatFrames.length).toBeGreaterThan(10);
    expect(report.pendingScrollMutations).toBe(0);
    expect(pendingScrollFrames).toEqual([]);
    expect(invisiblePromptFrames).toEqual([]);
    expect(report.promptNodeRemounts).toBe(0);
    expect(heroFrames).toEqual([]);
  });
});
