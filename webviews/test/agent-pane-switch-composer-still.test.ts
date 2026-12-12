// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Leo, 2026-12-08: "sometimes the composer jumps at the bottom when loading between sessions".
//
// A chat switch never moves or resizes the composer while the new chat's transcript loads. Chats
// with long and short transcripts and composers in different states (empty, a several-line draft,
// a draft with an attachment chip saved in acpmux), against the stand-in acpmux, its attach slow as
// a busy daemon's. Every frame rendered from the switch until the page settles records the dock's
// and the composer's box and which chat shows; the composer may change at most once, on the frame
// the new chat draws, straight to its final box. Before: the chips came from their own read after
// the chat drew (the old chat's chips stayed until then) and the field grew to them on the tile
// spring, its top edge sliding up 29 px over 180 ms (keptAttachments.ts `peek`, fieldGrowth.ts
// `holdGrowthStill`).
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { COMPOSER_EDITOR, MAIN_DOCK } from "../src/agent-session/acpmux/composerSelectors";
import { installRenderedFrames } from "./support/renderedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

type Box = { top: number; height: number };
type Frame = {
  at: number;
  dock: Box | null;
  composer: Box | null;
  old: boolean;
  fresh: boolean;
  typed?: number;
  chips?: number;
};

await requireBrowserLane("agent-pane-switch-composer-still.test.ts", async () => {
  setDefaultTimeout(280_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-switch-composer-still: skipping (run `bunx playwright install chromium`)");
    describe.skip("switch composer still", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const START = Date.UTC(2026, 11, 8, 9, 0, 0);
  /// A busy daemon's attach: longer than the switch hold, so the switch shows its loading state.
  const ATTACH_MS = Number(process.env.SWITCH_ATTACH_MS ?? 600);
  const modes = (current: string) => ({
    currentModeId: current,
    availableModes: [
      { id: "default", name: "Manual", description: "Always ask before making changes" },
      { id: "acceptEdits", name: "Accept edits", description: "Edit files without asking" },
      { id: "bypassPermissions", name: "Bypass permissions", description: "Accepts all permissions" },
    ],
  });
  const chat = (sessionId: string, title: string, last: string, turns: number, mode: string) => {
    const listed = {
      sessionId,
      cwd: "/home/dev/uploader",
      title,
      harness: "claude",
      family: "claude",
      model: "claude-sonnet",
      status: "idle",
      turnCount: turns,
      updatedAt: START,
      currentModeId: mode,
    };
    const steps: [string, string, Record<string, unknown>][] = [];
    for (let turn = 0; turn < turns; turn++) {
      const reply =
        turn === turns - 1
          ? last
          : `Turn ${turn + 1} of ${title}: ` + "the uploader retries each chunk with backoff. ".repeat(12);
      steps.push(
        ["mux", "user_message", { text: `${title} step ${turn + 1}` }],
        ["mux", "turn_started", {}],
        [
          "in",
          "agent_message_chunk",
          {
            method: "session/update",
            params: {
              sessionId,
              update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: reply } },
            },
          },
        ],
        ["mux", "turn_result", { status: "completed" }],
      );
    }
    const events = steps.map(([dir, kind, msg], index) => ({
      sessionId,
      seq: index + 1,
      at: START + index * 1000,
      dir,
      kind,
      msg,
    }));
    return { listed, attached: { ...listed, modes: modes(mode) }, events };
  };
  const LONG = chat("0190a000-0000-7000-8000-0000000001a1", "Uploader retry", "Retry added.", 30, "bypassPermissions");
  const SHORT = chat("0190a000-0000-7000-8000-0000000001a2", "Docs pass", "Docs updated.", 1, "default");
  const OTHER = chat("0190a000-0000-7000-8000-0000000001a3", "Release notes", "Notes drafted.", 8, "acceptEdits");
  const chats = new Map([LONG, SHORT, OTHER].map((entry) => [entry.listed.sessionId, entry]));

  /// acpmux's durable drafts, as `_acpmux/draft_set` saves them.
  const drafts = new Map<string, string>();
  const chips = new Map<string, unknown[]>();
  const DRAFT_MS = Number(process.env.SWITCH_DRAFT_MS ?? 120);
  function answer(method: string, params: Record<string, any>): unknown {
    switch (method) {
      case "_acpmux/draft_get": {
        const id = String(params.sessionId);
        return params.attachments
          ? { draft: drafts.get(id) ?? "", attachments: chips.get(id) ?? [] }
          : { draft: drafts.get(id) ?? "" };
      }
      case "_acpmux/draft_set":
        if (typeof params.text === "string") drafts.set(String(params.sessionId), params.text);
        if (Array.isArray(params.attachments)) chips.set(String(params.sessionId), params.attachments);
        return {};
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [...chats.values()].map((entry) => entry.listed) };
      case "_acpmux/attach": {
        const entry = chats.get(String(params.sessionId))!;
        return { session: entry.attached, lastSeq: entry.events.length, events: entry.events };
      }
      case "_acpmux/events": {
        const entry = chats.get(String(params.sessionId));
        return { events: [], hasMore: false, lastSeq: entry?.events.length ?? 0 };
      }
      default:
        return null;
    }
  }
  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const url = (session: string) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const params = new URLSearchParams({ endpoint: `ws://127.0.0.1:${daemon!.port}/`, token: "t", session });
    return `http://127.0.0.1:${port}/#${params.toString()}`;
  };
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
          if (message.id === undefined) return;
          const reply = () =>
            ws.send(
              JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params ?? {}) }),
            );
          if (message.method === "_acpmux/attach") setTimeout(reply, ATTACH_MS);
          else if (message.method === "_acpmux/draft_get" || message.method === "_acpmux/draft_set")
            setTimeout(reply, DRAFT_MS);
          else reply();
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
        await warm.goto(url(SHORT.listed.sessionId));
        await warm.getByText("Docs updated.").waitFor({ timeout: 25_000 });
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
    void daemon?.stop(true);
  });

  /// Selects `to` and records every rendered frame's dock and composer box until `settleMs` after.
  async function switchFrames(page: Page, to: string, oldText: string, freshText: string, settleMs = 2000) {
    await page.evaluate(
      ({ to, oldText, freshText, settleMs, dock, editor }) => {
        const frames: Frame[] = [];
        (window as unknown as { composerFrames: Frame[] }).composerFrames = frames;
        const start = performance.now();
        const box = (element: Element | null | undefined): Box | null => {
          if (!element) return null;
          const rect = element.getBoundingClientRect();
          return { top: Math.round(rect.top * 10) / 10, height: Math.round(rect.height * 10) / 10 };
        };
        window.cmuxFrameSnapshots(
          () => {
            const text = document.body.innerText;
            const dockNode = document.querySelector(dock);
            return {
              at: performance.now() - start,
              dock: box(dockNode),
              composer: box(document.querySelector(editor)?.closest(".acpmux-composer")),
              old: text.includes(oldText),
              fresh: text.includes(freshText),
              typed: (document.querySelector(editor) as HTMLElement | null)?.innerText.length ?? -1,
              chips: document.querySelectorAll(
                ".acpmux-composer .acpmux-attachment, .acpmux-composer [data-attachment-id]",
              ).length,
            };
          },
          (snapshot) => {
            frames.push(snapshot);
            return performance.now() - start < settleMs;
          },
        );
        const actions = (window as { cmuxAcpmuxActions?: Record<string, (params: object) => Promise<unknown>> })
          .cmuxAcpmuxActions;
        void actions?.["chat.select"]?.({ sessionId: to });
      },
      { to, oldText, freshText, settleMs, dock: MAIN_DOCK, editor: COMPOSER_EDITOR },
    );
    await page.getByText(freshText).first().waitFor();
    await page.waitForFunction((settle) => {
      const frames = (window as unknown as { composerFrames: { at: number }[] }).composerFrames;
      return frames.length > 0 && frames.at(-1)!.at >= settle - 100;
    }, settleMs);
    return page.evaluate(() => (window as unknown as { composerFrames: Frame[] }).composerFrames);
  }

  const same = (a: Box | null, b: Box | null) =>
    a !== null && b !== null && Math.abs(a.top - b.top) < 0.6 && Math.abs(a.height - b.height) < 0.6;
  /// The composer's boxes as they change over the frames: one entry per change.
  function steps(frames: Frame[], pick: (frame: Frame) => Box | null) {
    const out: { at: number; box: Box | null; old: boolean; fresh: boolean }[] = [];
    for (const frame of frames) {
      const box = pick(frame);
      const last = out.at(-1);
      if (!last || !(same(last.box, box) || (last.box === null && box === null)))
        out.push({
          at: Math.round(frame.at),
          box,
          old: frame.old,
          fresh: frame.fresh,
          typed: frame.typed,
          chips: frame.chips,
        } as never);
    }
    return out;
  }
  function report(label: string, frames: Frame[]) {
    const composer = steps(frames, (frame) => frame.composer);
    const dock = steps(frames, (frame) => frame.dock);
    console.log(
      `${label}: ${frames.length} frames; composer ${JSON.stringify(composer)}; dock ${JSON.stringify(dock)}`,
    );
    return { composer, dock };
  }

  /// Opens `entry` and waits for its last reply. A page load the host's network drops
  /// (ERR_NETWORK_CHANGED on a busy runner) loads again, as the warm-up does.
  async function open(page: Page, entry: typeof LONG, text: string) {
    for (let attempt = 1; ; attempt++) {
      try {
        await page.goto(url(entry.listed.sessionId));
        await page.getByText(text).first().waitFor({ timeout: 30_000 });
        break;
      } catch (error) {
        if (attempt === 3) throw error;
      }
    }
    await page.waitForTimeout(800);
  }

  test("switching between chats with empty composers never moves the composer", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await installRenderedFrames(page);
    await open(page, LONG, "Retry added.");
    const legs: [typeof LONG, string, typeof LONG, string][] = [
      [LONG, "Retry added.", SHORT, "Docs updated."],
      [SHORT, "Docs updated.", OTHER, "Notes drafted."],
      [OTHER, "Notes drafted.", LONG, "Retry added."],
      [LONG, "Retry added.", SHORT, "Docs updated."],
    ];
    const moved: string[] = [];
    for (const [from, fromText, to, toText] of legs) {
      const frames = await switchFrames(page, to.listed.sessionId, fromText, toText);
      const { composer, dock } = report(`empty ${from.listed.title} -> ${to.listed.title}`, frames);
      if (composer.length !== 1)
        moved.push(`${from.listed.title} -> ${to.listed.title}: composer ${composer.length} boxes`);
      if (dock.length !== 1) moved.push(`${from.listed.title} -> ${to.listed.title}: dock ${dock.length} boxes`);
    }
    await page.close();
    expect(moved).toEqual([]);
  });

  test("switching to and from a chat with a draft resizes the composer once, straight to its box", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await installRenderedFrames(page);
    await open(page, LONG, "Retry added.");
    const editor = page.locator(COMPOSER_EDITOR).first();
    await editor.click();
    await page.keyboard.type("Line one of a draft");
    for (const line of ["line two", "line three", "line four"]) {
      await page.keyboard.press("Shift+Enter");
      await page.keyboard.type(line);
    }
    await page.waitForTimeout(800);
    const bad: string[] = [];
    const check = (label: string, frames: Frame[]) => {
      const { composer, dock } = report(label, frames);
      // At most one change, and that change lands on the frame the new chat draws.
      if (composer.length > 2) bad.push(`${label}: composer ${composer.length} boxes`);
      if (dock.length > 2) bad.push(`${label}: dock ${dock.length} boxes`);
      if (composer.length === 2 && !composer[1].fresh) bad.push(`${label}: composer changed before the new chat drew`);
    };
    check("draft LONG -> SHORT", await switchFrames(page, SHORT.listed.sessionId, "Retry added.", "Docs updated."));
    check("draft SHORT -> LONG", await switchFrames(page, LONG.listed.sessionId, "Docs updated.", "Retry added."));
    check("draft LONG -> OTHER", await switchFrames(page, OTHER.listed.sessionId, "Retry added.", "Notes drafted."));
    check("draft OTHER -> LONG", await switchFrames(page, LONG.listed.sessionId, "Notes drafted.", "Retry added."));
    await page.close();
    expect(bad).toEqual([]);
  });

  test("switching between two chats with drafts of different heights", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await installRenderedFrames(page);
    await open(page, OTHER, "Notes drafted.");
    const type = async (lines: string[]) => {
      await page.locator(COMPOSER_EDITOR).first().click();
      await page.keyboard.type(lines[0]);
      for (const line of lines.slice(1)) {
        await page.keyboard.press("Shift+Enter");
        await page.keyboard.type(line);
      }
      await page.waitForTimeout(800);
    };
    await type(["Two line draft", "second"]);
    await switchFrames(page, SHORT.listed.sessionId, "Notes drafted.", "Docs updated.");
    await type(["Six line draft", "2", "3", "4", "5", "6"]);
    const bad: string[] = [];
    const check = (label: string, frames: Frame[]) => {
      const { composer } = report(label, frames);
      if (composer.length > 2) bad.push(`${label}: composer ${composer.length} boxes`);
      if (composer.length === 2 && !composer[1].fresh) bad.push(`${label}: composer changed before the new chat drew`);
    };
    for (let round = 0; round < 3; round++) {
      check(
        `drafts SHORT -> OTHER ${round}`,
        await switchFrames(page, OTHER.listed.sessionId, "Docs updated.", "Notes drafted."),
      );
      check(
        `drafts OTHER -> SHORT ${round}`,
        await switchFrames(page, SHORT.listed.sessionId, "Notes drafted.", "Docs updated."),
      );
    }
    await page.close();
    expect(bad).toEqual([]);
  });

  const SEEDED_TEXT = "Seeded draft line one\n\nline two\n\nline three\n\nline four";
  /// A chat this page never showed, with a several-line draft and a chip saved in acpmux.
  const seeded = chat("0190a000-0000-7000-8000-0000000001a4", "Seeded draft", "Seed ready.", 6, "default");
  const seed = (withChip: boolean) => {
    chats.set(seeded.listed.sessionId, seeded);
    drafts.set(seeded.listed.sessionId, SEEDED_TEXT);
    chips.set(
      seeded.listed.sessionId,
      withChip
        ? [{ id: "chip-1", kind: "text", name: "notes.txt", mimeType: "text/plain", size: 11, text: "hello notes" }]
        : [],
    );
  };

  for (const withChip of [false, true]) {
    test(`switching to a chat never shown here with a saved draft${withChip ? " and a chip" : ""}`, async () => {
      seed(withChip);
      const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
      await installRenderedFrames(page);
      await open(page, LONG, "Retry added.");
      const frames = await switchFrames(page, seeded.listed.sessionId, "Retry added.", "Seed ready.", 5000);
      const { composer } = report(`unseen draft${withChip ? "+chip" : ""} LONG -> SEEDED`, frames);
      await page.close();
      // A chat this page never read: its draft and chips are read while its rows load, so the
      // composer takes their box on the frame the chat draws, not a round trip after.
      const bad: string[] = [];
      if (composer.length > 2) bad.push(`composer ${composer.length} boxes`);
      if (composer.length === 2 && !composer[1].fresh) bad.push("composer changed before the new chat drew");
      expect(bad).toEqual([]);
    });
  }

  test("switching back and forth between a chat with a chip and one without", async () => {
    seed(true);
    // SWITCH_VIDEO_DIR=DIR records the switches as a video, for a PR's before and after.
    const video = process.env.SWITCH_VIDEO_DIR;
    const page = await browser!.newPage({
      viewport: { width: 900, height: 760 },
      ...(video ? { recordVideo: { dir: video, size: { width: 900, height: 760 } } } : {}),
    });
    await installRenderedFrames(page);
    await open(page, SHORT, "Docs updated.");
    // Each chat shown once first: the page has read both chats' drafts and chips.
    await switchFrames(page, seeded.listed.sessionId, "Docs updated.", "Seed ready.", 2500);
    // The draft read ahead of the switch is acpmux's, shown once: never doubled by the composer's own read.
    expect(await page.locator(COMPOSER_EDITOR).first().innerText()).toContain("line four");
    expect(drafts.get(seeded.listed.sessionId)).toBe(SEEDED_TEXT);
    expect((await page.locator(COMPOSER_EDITOR).first().innerText()).split("Seeded draft line one").length).toBe(2);
    await switchFrames(page, SHORT.listed.sessionId, "Seed ready.", "Docs updated.", 2500);
    const bad: string[] = [];
    for (let round = 0; round < 3; round++) {
      for (const [label, to, fromText, toText] of [
        [`chip SHORT -> SEEDED ${round}`, seeded.listed.sessionId, "Docs updated.", "Seed ready."],
        [`chip SEEDED -> SHORT ${round}`, SHORT.listed.sessionId, "Seed ready.", "Docs updated."],
      ] as const) {
        const { composer } = report(label, await switchFrames(page, to, fromText, toText));
        if (composer.length > 2) bad.push(`${label}: composer ${composer.length} boxes`);
        if (composer.length === 2 && !composer[1].fresh)
          bad.push(`${label}: composer changed before the new chat drew`);
      }
    }
    await page.close();
    expect(bad).toEqual([]);
  });
});
