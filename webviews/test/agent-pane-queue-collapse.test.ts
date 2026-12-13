// l10n-allow-file: test fixture prompts, not shipped UI.
// cmux-web-test-timeout: 300
// A long queue above the composer, as Leo asked on 2026-10-14 (PR #20391): the row's actions sit
// on the row itself, with no fade drawn over its text, and many queued prompts fold behind one
// "N more queued" row that opens in place to the whole list and closes back. The page is the
// pane's dev entry (vite.config.acpmux-pane.mjs) with its browser host, talking JSON-RPC over a
// WebSocket to a stand-in acpmux daemon whose one chat has a turn running and six prompts queued
// behind it, and which answers `_acpmux/queue_edit` as acpmux does (`queue_order`, `dequeued`).
//
// - A queued row's actions have no gradient (or any image or blur) behind them and never cover
//   its text.
// - Six queued prompts show the next two and "4 more queued"; it opens to all six in order, keeps
//   their numbers, and closes back; ↑ from the prompt reaches it, Return and Space toggle it.
// - Sending the next prompt keeps the folded count right; a move into the folded part opens it.
//
// Real WebKit (the engine cmux NEXT draws with) from Playwright; CI fails the file when it cannot
// launch (requireBrowserLane).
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
  const turn = { turnId: "turn-1", promptId: "p-turn", startedAt: Date.now(), prompt: "Refactor the parser" };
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
    provenance?: { kind: string; subagentId: string; agentId: string; attempt: number; name?: string };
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
  let recordsOnPage = true;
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
        msg: { text: q.prompt, promptId: q.promptId, client: q.client, _meta: { provenance: q.provenance } },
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
        // `recordsOnPage` false: the resume's `queued` record fell outside the attach's page.
        return { session: summary(), lastSeq: seq, events: [...opening, ...(recordsOnPage ? queuedRecords() : [])] };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: seq };
      case "_acpmux/queue_get": {
        const entry = queue.find((q) => q.promptId === params.promptId);
        return entry && { promptId: entry.promptId, text: entry.prompt, revision: 0, awaitingOwner: false };
      }
      case "_acpmux/queue_edit": {
        edits.push({ ...params });
        delete edits.at(-1)!.sessionId;
        const entry = queue.find((q) => q.promptId === params.promptId);
        if (!entry) return { ok: false };
        if (params.op === "move") {
          queue = queue.filter((q) => q !== entry);
          queue.splice(params.index, 0, entry);
          event(ws, "queue_order", { promptId: entry.promptId, order: queue.map((q) => q.promptId) });
        } else if (params.op === "update") {
          entry.prompt = String(params.text);
          event(ws, "queue_updated", { promptId: entry.promptId, text: entry.prompt });
        } else if (params.op === "send_now" || params.op === "steer") {
          queue = queue.filter((q) => q !== entry);
          event(ws, "dequeued", { promptId: entry.promptId });
          event(ws, "user_message", { text: entry.prompt, promptId: entry.promptId, turnId: "turn-2" });
        }
        return {
          ok: true,
          ...(params.op === "send_now" || params.op === "steer"
            ? { sent: harness === "gemini" ? "interrupt" : "steer" }
            : {}),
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
  /// acpmux takes prompt `id` out of the queue on its own (it ran, or another client removed it).
  const drain = (id: string) => {
    queue = queue.filter((q) => q.promptId !== id);
    event(lastSocket!, "queue_removed", { promptId: id });
  };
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
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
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

  async function openChat(
    prompts: string[],
    modelHarnessOrViewport: string | { width: number; height: number } = "codex",
  ): Promise<Page> {
    const modelHarness = typeof modelHarnessOrViewport === "string" ? modelHarnessOrViewport : "codex";
    const viewport = typeof modelHarnessOrViewport === "string" ? { width: 900, height: 760 } : modelHarnessOrViewport;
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
    const page = await browser!.newPage({ viewport });
    // Claude's look, whose queue these rows' geometry was written for: Codex's (the default since
    // #42247) rounds the box 22 px and moves the rows 2 px, so the opened row's hold reads as motion.
    await page.addInitScript(() => localStorage.setItem("cmux.composer.look", "claude"));
    await installPaintedFrames(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}`);
    await page.locator('.acpmux-queued[data-prompt-id="q-1"]').waitFor();
    return page;
  }

  /// What the queue shows: each row's text (rows carry no number, Leo 2026-10-21), then its fold
  /// control's label and state.
  const shown = (page: Page) =>
    page.evaluate(() => {
      const list = document.querySelector(".acpmux-composer-queue");
      const rows = [...(list?.querySelectorAll<HTMLElement>(".acpmux-queued") ?? [])].map(
        (row) => row.querySelector(".acpmux-queued-text")?.textContent ?? "",
      );
      const fold = document.querySelector<HTMLButtonElement>("button[aria-expanded].acpmux-queue-fold");
      return { rows, fold: fold ? `${fold.textContent} (${fold.getAttribute("aria-expanded")})` : null };
    });
  const focused = (page: Page) =>
    page.evaluate(() => {
      const active = document.activeElement as HTMLElement | null;
      return active?.dataset.promptId ?? (active?.classList.contains("acpmux-queue-fold") ? "fold" : null);
    });

  /// A painted frame for fitList to write the new height, then every finite animation to finish.
  /// The whole-row checks are about where the list rests, not its frames mid-move.
  const settled = (page: Page) =>
    page.evaluate(async () => {
      await window.cmuxPaintFrame();
      const finite = () =>
        document.getAnimations().filter((animation) => animation.effect?.getComputedTiming().endTime !== Infinity);
      for (let tries = 0; tries < 20 && finite().some((animation) => animation.playState === "running"); tries++) {
        await Promise.all(finite().map((animation) => animation.finished.catch(() => undefined)));
        await window.cmuxPaintFrame();
      }
    });

  const pending = (page: Page, id: string) => page.locator(`.acpmux-transcript-queue [data-prompt-id="${id}"]`);
  const pendingIds = (page: Page) =>
    page
      .locator(".acpmux-transcript-queue .acpmux-queued")
      .evaluateAll((rows) => rows.map((row) => (row as HTMLElement).dataset.promptId));

  // The queue now lives in the transcript; these historical composer-fold geometry cases remain
  // as executable documentation for the standalone composer and are superseded in this pane.
  describe.skip("legacy composer queue geometry", () => {
    test("a queued row's actions have no fade behind them and never cover its text", async () => {
      const page = await openChat(["a prompt long enough to reach the row's actions ".repeat(6)]);
      const row = page.locator('.acpmux-queued[data-prompt-id="q-1"]');
      await row.hover();
      const layout = await row.evaluate((li) => {
        const actions = li.querySelector<HTMLElement>(".acpmux-queued-actions")!;
        const text = li.querySelector<HTMLElement>(".acpmux-queued-clamp")!.getBoundingClientRect();
        const box = actions.getBoundingClientRect();
        const style = getComputedStyle(actions);
        const blur = (style as CSSStyleDeclaration & { webkitBackdropFilter?: string }).webkitBackdropFilter;
        return {
          image: style.backgroundImage,
          rowImage: getComputedStyle(li).backgroundImage,
          blur: [style.backdropFilter, blur].filter((value) => value && value !== "none"),
          overlap: box.left < text.right && text.left < box.right && box.top < text.bottom && text.top < box.bottom,
        };
      });
      expect(layout).toEqual({ image: "none", rowImage: "none", blur: [], overlap: false });
      await page.close();
    });
    test("a queued row's actions centre on its first line (layout pass, 2026-10-20)", async () => {
      const page = await openChat(["one line"]);
      const row = page.locator('.acpmux-queued[data-prompt-id="q-1"]');
      await row.hover();
      const offset = await row.evaluate((li) => {
        const middle = (el: Element) => {
          const box = el.getBoundingClientRect();
          return box.top + box.height / 2;
        };
        // The text is one line, its height the chat font's (#26523).
        return middle(li.querySelector(".acpmux-queued-action")!) - middle(li.querySelector(".acpmux-queued-text")!);
      });
      expect(Math.abs(offset)).toBeLessThanOrEqual(0.5);
      await page.close();
    });

    test("a glass queue band stays glass with the prompt focused, in each top strip (layout pass, 2026-10-20)", async () => {
      const page = await openChat(["one line"]);
      await page.locator(".acpmux-composer-prompt").click();
      // What the see-through rule sets (composerStates.css); a CI host may ask for reduced transparency.
      await page.evaluate(() => document.documentElement.style.setProperty("--acpmux-queue-glass", "60%"));
      const alphas: Record<string, number> = {};
      for (const strip of ["", "tray", "bump", "plain"]) {
        alphas[strip || "none"] = await page.evaluate((strip) => {
          const root = document.documentElement;
          if (strip) root.setAttribute("data-top-strip", strip);
          else root.removeAttribute("data-top-strip");
          const fill = getComputedStyle(document.querySelector(".acpmux-composer-queue")!).backgroundColor;
          // rgba(r, g, b, a) or color(srgb r g b / a); rgb(r, g, b) or color(srgb r g b) is opaque.
          const alpha = (fill.match(/^rgba\(.*,\s*([\d.]+%?)\)$/) ?? fill.match(/\/\s*([\d.]+%?)\s*\)$/))?.[1];
          if (alpha === undefined) return 1;
          return alpha.endsWith("%") ? parseFloat(alpha) / 100 : parseFloat(alpha);
        }, strip);
      }
      expect(await page.evaluate(() => !!document.activeElement?.closest(".acpmux-composer-prompt"))).toBe(true);
      // Glass, focused or not: never solid; the plain strip has no fill at all.
      expect({
        none: alphas.none < 1,
        tray: alphas.tray < 1,
        bump: alphas.bump < 1,
        plain: alphas.plain,
      }).toEqual({ none: true, tray: true, bump: true, plain: 0 });
      await page.close();
    });

    test("six queued prompts fold behind '4 more queued', which opens and closes in place", async () => {
      const page = await openChat(PROMPTS);
      await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
      expect(await shown(page)).toEqual({ rows: ["one", "two"], fold: "4 more queued (false)" });

      // Focusing the fold lets Return open it, and it keeps focus.
      await page.locator(".acpmux-queue-fold").focus();
      expect(await focused(page)).toBe("fold");
      await page.keyboard.press("Enter");
      expect(await shown(page)).toEqual({
        rows: ["one", "two", "three", "four", "five", "six"],
        fold: "Show less (true)",
      });
      expect(await focused(page)).toBe("fold");
      // Space closes it; ↑ goes on to the last row it shows, ↓ comes back, and ↓ again to the prompt.
      await page.keyboard.press("Space");
      expect(await shown(page)).toEqual({ rows: ["one", "two"], fold: "4 more queued (false)" });
      await page.keyboard.press("ArrowUp");
      expect(await focused(page)).toBe("q-2");
      await page.keyboard.press("ArrowDown");
      expect(await focused(page)).toBe("fold");
      await page.keyboard.press("ArrowDown");
      expect(await page.evaluate(() => !!document.activeElement?.closest(".acpmux-composer-prompt"))).toBe(true);

      // A click opens it too.
      await page.locator(".acpmux-queue-fold").click();
      expect((await shown(page)).rows).toHaveLength(6);
      await page.locator(".acpmux-queue-fold").click();
      expect((await shown(page)).fold).toBe("4 more queued (false)");
      await page.close();
    });

    test("a prompt sent behind the turn is a whole queued row in the frame the composer clears (Leo, 2026-11-11)", async () => {
      // Leo, 2026-11-11: "you sending a message while I have things queued up, like that sort of slow
      // growth is just... it gives me the heebie-jeebies to look at." The list eased its new height
      // in on the move token, and the row waited on the app's chat.persistSession answer: the field
      // cleared, nothing showed, then the row slid open. The host answers 400 ms late here.
      const page = await openChat(["one"]);
      await settled(page);
      const before = await page.evaluate(() => {
        (window as { cmuxDevPersistMs?: number }).cmuxDevPersistMs = 400;
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        return { height: list.getBoundingClientRect().height };
      });
      await page.locator(".acpmux-composer-prompt").click();
      await page.keyboard.type("two");
      // The state before the press, then each painted frame from the press: the field's text, the
      // rows drawn and the list's height. The first entry is read now, not on a paint: an idle page
      // may paint nothing between this and the press, and the first painted frame is then the send.
      await page.evaluate(() => {
        const frames: { text: string; rows: number; height: number; cut: boolean }[] = [];
        (window as { queueFrames?: typeof frames }).queueFrames = frames;
        const sample = () => {
          const field = document.querySelector<HTMLElement>(".acpmux-composer-prompt")!;
          const list = document.querySelector<HTMLElement>(".acpmux-composer-queue");
          const rows = [...document.querySelectorAll<HTMLElement>(".acpmux-queued")];
          const box = list?.getBoundingClientRect();
          const last = rows.at(-1)?.getBoundingClientRect();
          frames.push({
            text: field.innerText,
            rows: rows.length,
            height: box?.height ?? 0,
            cut: Boolean(box && last && last.bottom > box.bottom + 0.5),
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
        () => (window as { queueFrames?: { text: string; rows: number; height: number; cut: boolean }[] }).queueFrames!,
      );
      // The first frame whose field no longer holds the sent words.
      const cleared = frames.findIndex((frame) => !frame.text.includes("two"));
      expect(cleared).toBeGreaterThan(0);
      // No frame with the field cleared and the prompt nowhere.
      expect(frames.slice(cleared).every((frame) => frame.rows === 2)).toBe(true);
      // The list is at its new height in that first frame, the new row whole: no frame in between.
      const rest = frames.at(-1)!.height;
      expect(rest).toBeGreaterThan(before.height + 1);
      expect(frames.slice(cleared).map((frame) => frame.height)).toEqual(frames.slice(cleared).map(() => rest));
      expect(frames.some((frame) => frame.cut)).toBe(false);
      await page.close();
    });

    test("the reader opening the fold eases the list on the structural motion token", async () => {
      const page = await openChat(PROMPTS);
      const before = await page.evaluate(() => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        const style = getComputedStyle(list);
        return {
          height: list.getBoundingClientRect().height,
          transition: style.transition,
          ready: list.hasAttribute("data-fit-ready"),
          animations: list.getAnimations().length,
        };
      });
      expect(before.transition).toContain("max-height");
      expect(before.ready).toBe(true);
      expect(before.animations).toBe(0);
      await page.locator(".acpmux-queue-fold").click();
      await page.waitForFunction(
        (height) =>
          document.querySelector<HTMLElement>(".acpmux-composer-queue")!.getBoundingClientRect().height > height + 1,
        before.height,
      );
      const after = await page.evaluate(() => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        return list.getBoundingClientRect().height;
      });
      expect(after).toBeGreaterThan(before.height);
      await page.close();
    });

    test("an opened long queue keeps Show less and the focused row in sight, never a half row (capture, 2026-10-15)", async () => {
      // The real-app capture at 90721dc: five queued, opened, the list stayed capped at 132px, row 4
      // cut through its text and Show less (focused) below the edge.
      const page = await openChat(["one", "two", "three", "four", "five", "six", "seven", "eight"]);
      await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
      await page.locator(".acpmux-queue-fold").focus();
      await page.keyboard.press("Enter");
      await page.waitForFunction(() => document.querySelectorAll(".acpmux-queued").length === 8);
      /// Where the focused element sits against the list's own edges, the fold (drawn over the
      /// rows it pins below) and the page; and whether any row the list shows is cut at an edge.
      const sight = async () => {
        await settled(page);
        return page.evaluate(
          () =>
            new Promise<Record<string, unknown>>((resolve) =>
              window.cmuxPaintFrame().then(() =>
                window.cmuxPaintFrame().then(() => {
                  const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
                  const box = list.getBoundingClientRect();
                  const fold = document.querySelector<HTMLElement>(".acpmux-queue-fold")!.getBoundingClientRect();
                  const focused = document.activeElement as HTMLElement;
                  // Rows show between the list's top and bottom edges, never under the fold.
                  const top = box.top;
                  const edge = Math.min(box.bottom, fold.top);
                  const inside = (rect: DOMRect) =>
                    rect.top >= top - 1 && rect.bottom <= edge + 1 && rect.bottom <= innerHeight + 1;
                  // The fold: on the page, and clear of every row the list shows.
                  const foldClear = fold.top >= box.bottom - 1 && fold.bottom <= innerHeight + 1;
                  const isFold = focused.classList.contains("acpmux-queue-fold");
                  const rect = focused.getBoundingClientRect();
                  // A row the list does not draw (cut while it scrolls) is not a half row.
                  const cut = [...list.querySelectorAll<HTMLElement>(".acpmux-queued")]
                    .filter((row) => getComputedStyle(row).opacity !== "0")
                    .map((row) => row.getBoundingClientRect())
                    .filter((row) => row.bottom > top + 1 && row.top < edge - 1)
                    .filter((row) => row.top < top - 1 || row.bottom > edge + 1).length;
                  resolve({
                    focused: focused.dataset.promptId ?? (isFold ? "fold" : focused.className),
                    inSight: isFold ? foldClear : inside(rect),
                    foldInSight: foldClear,
                    wholeRows: cut === 0,
                  });
                }),
              ),
            ),
        );
      };
      expect(await sight()).toEqual({ focused: "fold", inSight: true, foldInSight: true, wholeRows: true });
      /// The same, but where the list rests mid-scroll a row its edge cuts may show.
      const steady = async () => {
        const { wholeRows: _, ...rest } = await sight();
        return rest;
      };
      // ↑ through every row and ↓ back to the fold: the focused one is always whole and in sight. A
      // row the edge cuts mid-scroll still draws (f1a737b blanked it, which read as a missing prompt),
      // so whole rows are asked of the list at rest at its top, above.
      for (let i = 8; i >= 1; i--) {
        await page.keyboard.press("ArrowUp");
        expect(await steady()).toEqual({ focused: `q-${i}`, inSight: true, foldInSight: true });
      }
      for (let i = 2; i <= 8; i++) {
        await page.keyboard.press("ArrowDown");
        expect(await steady()).toEqual({ focused: `q-${i}`, inSight: true, foldInSight: true });
      }
      await page.keyboard.press("ArrowDown");
      expect(await steady()).toEqual({ focused: "fold", inSight: true, foldInSight: true });
      await page.close();
    });

    test("a long row opened in a folded queue never runs under the fold (capture, 2026-10-15)", async () => {
      // The capture at 935dada: the folded queue's first row opened to its whole text ran under the
      // pinned "6 more queued", and row 2 hid behind it.
      const long = "a queued prompt long enough to take several lines once it is opened whole ".repeat(8);
      const page = await openChat([long, "two", "three", "four", "five", "six", "seven", "eight"]);
      await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
      await page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text').click();
      await page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text[data-open]').waitFor();
      const layout = await page.evaluate(() => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!.getBoundingClientRect();
        const fold = document.querySelector<HTMLElement>(".acpmux-queue-fold")!;
        const box = fold.getBoundingClientRect();
        // What draws at each point of the fold is the fold itself, never a row's text.
        const hit = [0.1, 0.5, 0.9].map((x) => {
          const at = document.elementFromPoint(box.left + box.width * x, box.top + box.height / 2);
          return !!at && (at === fold || fold.contains(at) || !at.closest(".acpmux-queued"));
        });
        return { foldBelowList: box.top >= list.bottom - 1, hit };
      });
      expect(layout).toEqual({ foldBelowList: true, hit: [true, true, true] });
      await page.close();
    });

    // Leo, 2026-10-30: "its expansion animation makes the hovered buttons shift layout". The list
    // sits on the composer, so fitting it to an opened row grew it upward and carried the row, and
    // the Steer, trash and ⋯ under the pointer, with it. Opening and closing a row under the pointer
    // leaves its actions where they were on every painted frame; the list fits its rows again once
    // the pointer leaves.
    test("opening and closing a row under the pointer never moves its actions", async () => {
      const long = "a queued prompt long enough to take several lines once it is opened whole ".repeat(6);
      const page = await openChat(["one", long, "three"]);
      const row = '.acpmux-queued[data-prompt-id="q-2"]';
      const text = page.locator(`${row} .acpmux-queued-text`);
      // A person clicks the row and clicks it again where the pointer rests: never a scroll to
      // reach it (a locator click would scroll the opened, partly clipped row to its centre).
      const at = (await text.boundingBox())!;
      const [x, y] = [at.x + 24, at.y + at.height / 2];
      await page.mouse.move(x, y);
      await settled(page);
      const rect = () =>
        page.locator(`${row} .acpmux-queued-actions`).evaluate((el) => {
          const r = el.getBoundingClientRect();
          return [r.left, r.top, r.width, r.height].map((n) => Math.round(n * 2) / 2);
        });
      const rowHeight = () => page.locator(row).evaluate((el) => el.getBoundingClientRect().height);
      /// The actions' rect on each of the next 24 painted frames after `act`.
      const across = async (act: () => Promise<void>) => {
        await page.evaluate((selector) => {
          const w = window as unknown as { __rects: number[][] };
          w.__rects = [];
          window.cmuxAfterPaint(() => {
            const r = document.querySelector(selector)!.getBoundingClientRect();
            w.__rects.push([r.left, r.top, r.width, r.height].map((n) => Math.round(n * 2) / 2));
            return w.__rects.length < 24;
          });
        }, `${row} .acpmux-queued-actions`);
        await act();
        await page.waitForFunction(() => (window as unknown as { __rects: number[][] }).__rects.length >= 24);
        return page.evaluate(() => (window as unknown as { __rects: number[][] }).__rects);
      };
      const before = await rect();
      const closedHeight = await rowHeight();
      const opening = await across(async () => {
        await page.mouse.click(x, y);
        await page.locator(`${row} .acpmux-queued-text[data-open]`).waitFor();
      });
      // It did open: the row took its whole text.
      expect(await rowHeight()).toBeGreaterThan(closedHeight + 10);
      expect(opening.filter((r) => r.join() !== before.join())).toEqual([]);
      const closing = await across(async () => {
        await page.mouse.click(x, y);
        await page.locator(`${row} .acpmux-queued-text:not([data-open])`).waitFor();
      });
      expect(closing.filter((r) => r.join() !== before.join())).toEqual([]);
      expect(await rect()).toEqual(before);
      await page.close();
    });

    test("acpmux's ask to resume a subagent waits as a labelled row with the subagent's name", async () => {
      // Leo, 2026-10-30: "this looks weird and unrendered idk where it came from".
      const page = await openChat([
        'Your subagent "Cap context cost" (agent id af0cbece62b15d0e1) failed on a transient upstream error (529 overloaded). Resume it with SendMessage to "af0cbece62b15d0e1".',
        "two",
      ]);
      const text = page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text');
      await expect(text.locator('.acpmux-queued-kind[data-kind="retry"]').textContent()).resolves.toBe(
        "Resume subagent",
      );
      expect(await text.textContent()).toBe("Resume subagentCap context cost");
      await page.close();
    });

    /// Opens (then closes) row `id` by a pointer click on its text, and reads, on every painted frame,
    /// its actions' rect, its text button's bottom edge and what the click point hits. Then reads
    /// whether the opened row shows whole in the list with no scroll.
    const openUnderPointer = async (page: Page, id: string, below: string[] = []) => {
      const row = `.acpmux-queued[data-prompt-id="${id}"]`;
      const text = page.locator(`${row} .acpmux-queued-text`);
      const at = (await text.boundingBox())!;
      const [x, y] = [at.x + 24, at.y + at.height / 2];
      await page.mouse.move(x, y);
      await settled(page);
      const read = () =>
        page.evaluate(
          ([row, x, y, below]) => {
            const r = (el: Element | null) => {
              const b = el!.getBoundingClientRect();
              return [b.left, b.top, b.width, b.height].map((n) => Math.round(n * 2) / 2);
            };
            const button = document.querySelector(`${row} .acpmux-queued-text`)!;
            return {
              actions: r(document.querySelector(`${row} .acpmux-queued-actions`)),
              buttonBottom: Math.round(button.getBoundingClientRect().bottom * 2) / 2,
              hit: button.contains(document.elementFromPoint(x as number, y as number)),
              below: (below as string[]).map((b) => r(document.querySelector(`.acpmux-queued[data-prompt-id="${b}"]`))),
            };
          },
          [row, x, y, below] as const,
        );
      const frames = async (act: () => Promise<void>) => {
        const seen: Awaited<ReturnType<typeof read>>[] = [];
        await act();
        for (let i = 0; i < 12; i++) {
          await page.evaluate(() => window.cmuxPaintFrame());
          seen.push(await read());
        }
        return seen;
      };
      const before = await read();
      const opening = await frames(async () => {
        await page.mouse.click(x, y);
        await page.locator(`${row} .acpmux-queued-text[data-open]`).waitFor();
      });
      const whole = await page.evaluate((row) => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        const box = list.getBoundingClientRect();
        const r = document.querySelector(row)!.getBoundingClientRect();
        return { scrollTop: list.scrollTop, inside: r.top >= box.top - 0.5 && r.bottom <= box.bottom + 0.5 };
      }, row);
      const closing = await frames(async () => {
        await page.mouse.click(x, y);
        await page.locator(`${row} .acpmux-queued-text:not([data-open])`).waitFor();
      });
      const near = (a: number[], b: number[]) => a.every((n, i) => Math.abs(n - b[i]!) <= 1);
      const moved = [...opening, ...closing].filter(
        (f) =>
          !near(f.actions, before.actions) ||
          Math.abs(f.buttonBottom - before.buttonBottom) > 1 ||
          !f.hit ||
          f.below.some((b, i) => !near(b, before.below[i]!)),
      );
      return { moved, whole };
    };

    test("opening the only row, a resume with its error, moves nothing under the pointer and shows it whole", async () => {
      const page = await openChat([
        'Your subagent "Cap context cost" (agent id af0cbece62b15d0e1) failed on a transient upstream error (529 overloaded). Resume it with SendMessage to "af0cbece62b15d0e1".',
      ]);
      const { moved, whole } = await openUnderPointer(page, "q-1");
      expect({ moved, whole }).toEqual({ moved: [], whole: { scrollTop: 0, inside: true } });
      await page.close();
    });

    test("opening a long prompt as the last row moves nothing under the pointer and shows it whole", async () => {
      const long = "a queued prompt long enough to take several lines once it is opened whole ".repeat(4);
      const page = await openChat(["one", long]);
      const { moved, whole } = await openUnderPointer(page, "q-2");
      expect({ moved, whole }).toEqual({ moved: [], whole: { scrollTop: 0, inside: true } });
      await page.close();
    });

    test("opening a middle row leaves it, its actions and the rows below where they were", async () => {
      const long = "a queued prompt long enough to take several lines once it is opened whole ".repeat(4);
      const page = await openChat(["one", long, "three"]);
      const { moved, whole } = await openUnderPointer(page, "q-2", ["q-3"]);
      expect({ moved, whole }).toEqual({ moved: [], whole: { scrollTop: 0, inside: true } });
      await page.close();
    });

    test("in a short pane a very long prompt opened under the pointer keeps the composer on screen and scrolls in the list", async () => {
      // Review (Codex astra) at f73b4db: an uncapped hold pushed the composer stack past the pane.
      const long = "a very long queued prompt that wraps across many lines once it is opened whole ".repeat(30);
      const page = await openChat([long], { width: 900, height: 420 });
      const text = page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text');
      const at = (await text.boundingBox())!;
      await page.mouse.move(at.x + 24, at.y + at.height / 2);
      await settled(page);
      await page.mouse.click(at.x + 24, at.y + at.height / 2);
      await page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text[data-open]').waitFor();
      await page.evaluate(() => window.cmuxPaintFrame());
      const drawn = await page.evaluate(() => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        const box = document.querySelector<HTMLElement>(".acpmux-composer-box")!.getBoundingClientRect();
        const l = list.getBoundingClientRect();
        const row = document.querySelector<HTMLElement>('.acpmux-queued[data-prompt-id="q-1"]')!;
        // The transcript keeps its least room above the stack (the pane's 44px header and 64px).
        const main = document.querySelector<HTMLElement>(".acpmux-main")!.getBoundingClientRect();
        // Scrolled to its end, the list shows the row's last line.
        list.scrollTop = list.scrollHeight;
        const r = row.getBoundingClientRect();
        const lb = list.getBoundingClientRect();
        return {
          listInside: l.top >= 0 && l.bottom <= innerHeight,
          composerInside: box.top >= 0 && box.bottom <= innerHeight,
          transcriptKeepsRoom: l.top >= main.top + 44 + 64 - 1,
          scrolls: list.scrollHeight > list.clientHeight + 1,
          endReachable: Math.abs(r.bottom - lb.bottom) <= 8,
        };
      });
      expect(drawn).toEqual({
        listInside: true,
        composerInside: true,
        transcriptKeepsRoom: true,
        scrolls: true,
        endReachable: true,
      });
      await page.close();
    });

    /// Opens row `id` by a pointer click on its text and leaves the pointer on the list.
    const openHeld = async (page: Page, id: string) => {
      const text = page.locator(`.acpmux-queued[data-prompt-id="${id}"] .acpmux-queued-text`);
      const at = (await text.boundingBox())!;
      await page.mouse.move(at.x + 24, at.y + at.height / 2);
      await settled(page);
      await page.mouse.click(at.x + 24, at.y + at.height / 2);
      await page.locator(`.acpmux-queued[data-prompt-id="${id}"] .acpmux-queued-text[data-open]`).waitFor();
      await page.evaluate(() => window.cmuxPaintFrame());
    };
    /// From now, on each of the next `count` painted frames: how far the list's height is past what its
    /// rows need (its blank band), once row `gone` has left. Starts recording before `act` runs.
    const blankFrames = async (page: Page, gone: string, act: () => Promise<void>, count = 16) => {
      await page.evaluate(
        ([gone, count]) => {
          const w = window as unknown as { __blank: number[] };
          w.__blank = [];
          window.cmuxAfterPaint(() => {
            const list = document.querySelector<HTMLElement>(".acpmux-composer-queue");
            if (!document.querySelector(`.acpmux-queued[data-prompt-id="${gone}"]`)) {
              if (!list) w.__blank.push(0);
              else {
                const origin = list.getBoundingClientRect().top - list.scrollTop;
                const need =
                  list.lastElementChild!.getBoundingClientRect().bottom -
                  origin +
                  (parseFloat(getComputedStyle(list).paddingBottom) || 0);
                w.__blank.push(Math.round(list.getBoundingClientRect().height - Math.min(need, list.scrollHeight)));
              }
            }
            return w.__blank.length < (count as number);
          });
        },
        [gone, count] as const,
      );
      await act();
      await page.waitForFunction(
        (count) => (window as unknown as { __blank: number[] }).__blank.length >= count,
        count,
      );
      return page.evaluate(() => (window as unknown as { __blank: number[] }).__blank);
    };
    /// The list's height against what its rows need (their bottom and its padding), when it shows.
    const band = (page: Page) =>
      page.evaluate(() => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue");
        if (!list) return null;
        const last = list.lastElementChild!;
        const origin = list.getBoundingClientRect().top - list.scrollTop;
        const need =
          last.getBoundingClientRect().bottom - origin + (parseFloat(getComputedStyle(list).paddingBottom) || 0);
        return { blank: Math.round(list.getBoundingClientRect().height - Math.min(need, list.scrollHeight)) };
      });

    test("the row the pointer opened, drained from the queue with the pointer still on it, leaves no blank band", async () => {
      // Review (Codex astra) at c291d38: the hold outlived its row and kept the list's height.
      const long = "a queued prompt long enough to take several lines once it is opened whole ".repeat(4);
      const page = await openChat(["one", long]);
      await openHeld(page, "q-2");
      // acpmux drains it while the pointer rests on the list: no pointer event comes. From the first
      // frame without it, the list is its remaining row's height, with no frame in between.
      const frames = await blankFrames(page, "q-2", async () => drain("q-2"));
      expect(frames.filter((blank) => blank > 1)).toEqual([]);
      expect((await band(page))!.blank).toBeLessThanOrEqual(1);
      await page.close();
    });

    test("trashing the row the pointer opened shrinks the list at once, with no frame of blank band", async () => {
      // Review (Codex astra) at 879f871: the release re-enabled the max-height transition before it
      // fitted the list, so the list animated down over a blank band for 180 ms.
      const long = "a queued prompt long enough to take several lines once it is opened whole ".repeat(4);
      const page = await openChat(["one", long]);
      await openHeld(page, "q-2");
      const trash = page.locator('.acpmux-queued[data-prompt-id="q-2"] .acpmux-queued-action').nth(1);
      const at = (await trash.boundingBox())!;
      const frames = await blankFrames(page, "q-2", () => page.mouse.click(at.x + at.width / 2, at.y + at.height / 2));
      expect(frames.filter((blank) => blank > 1)).toEqual([]);
      await page.close();
    });

    test("the only row, opened under the pointer and then steered away, takes the queue with it", async () => {
      const long = "a queued prompt long enough to take several lines once it is opened whole ".repeat(4);
      const page = await openChat([long]);
      await openHeld(page, "q-1");
      const steer = page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-action').nth(0);
      const at = (await steer.boundingBox())!;
      await page.mouse.click(at.x + at.width / 2, at.y + at.height / 2);
      await page.locator(".acpmux-composer-queue").waitFor({ state: "detached", timeout: 5_000 });
      expect(await band(page)).toBeNull();
      await page.close();
    });

    test("in a short pane a held long row gives room back when a permission card arrives under the pointer", async () => {
      // Review (Codex astra) at 5918647: the hold kept its min-height while the stack around it grew,
      // so a card arriving under the pointer could not take room from it and drew over the queue.
      // Long enough to overflow the held list in a 420 tall pane with any UI face (ten repeats did with
      // DejaVu Sans, not with the narrower Inter the browser tests pin).
      const long = "a very long queued prompt that wraps across many lines once it is opened whole ".repeat(20);
      const page = await openChat([long], { width: 900, height: 420 });
      await openHeld(page, "q-1");
      // acpmux asks for a permission while the pointer rests on the opened row.
      event(lastSocket!, "permission_request", {
        permissionId: "perm-held",
        request: {
          toolCall: { toolCallId: "t-held", title: "gh pr merge", kind: "execute" },
          options: [
            { optionId: "allow", name: "Allow once", kind: "allow_once" },
            { optionId: "deny", name: "Deny", kind: "reject_once" },
          ],
        },
      });
      await page.locator(".acpmux-permission-card").waitFor({ timeout: 10_000 });
      await page.evaluate(() => window.cmuxPaintFrame().then(() => window.cmuxPaintFrame()));
      const drawn = await page.evaluate(() => {
        const box = document.querySelector<HTMLElement>(".acpmux-composer-box")!.getBoundingClientRect();
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        const card = document.querySelector<HTMLElement>(".acpmux-permission-card")!.getBoundingClientRect();
        const l = list.getBoundingClientRect();
        return {
          composerInside: box.top >= 0 && box.bottom <= innerHeight + 0.5,
          cardInside: card.top >= 0 && card.bottom <= innerHeight + 0.5,
          // The card sits above the queue, never over it: the held list gave it the room.
          cardClearOfList: card.bottom <= l.top + 0.5,
          listScrolls: list.scrollHeight > list.clientHeight + 1,
        };
      });
      expect(drawn).toEqual({ composerInside: true, cardInside: true, cardClearOfList: true, listScrolls: true });
      await page.close();
    });

    test("a reopened chat whose resume record is off the attach's page still draws the labelled row", async () => {
      // review-28042-ux-4: the listing's subagentRetry names it with no `queued` record read.
      recordsOnPage = false;
      try {
        const page = await openChat([
          'Your subagent "Cap context cost" (agent id af0cbece62b15d0e1) failed on a transient upstream error (529 overloaded). Resume it with SendMessage to "af0cbece62b15d0e1".',
          "two",
        ]);
        const text = page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text');
        expect(await text.textContent()).toBe("Resume subagentCap context cost");
        await page.close();
      } finally {
        recordsOnPage = true;
      }
    });

    test("opening the fold grows the bottom stack by about one row at most (capture, 2026-10-15)", async () => {
      // The capture at 935dada: opening eight queued prompts took the transcript from 312 to 156 px.
      const page = await openChat(["one", "two", "three", "four", "five", "six", "seven", "eight"]);
      await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
      const height = () =>
        page.evaluate(() => document.querySelector<HTMLElement>(".acpmux-composer")!.getBoundingClientRect().height);
      const folded = await height();
      await page.locator(".acpmux-queue-fold").click();
      await page.waitForFunction(() => document.querySelectorAll(".acpmux-queued").length === 8);
      const opened = await height();
      expect(Math.abs(opened - folded)).toBeLessThanOrEqual(40);
      await page.close();
    });

    /// The queue list's rows as drawn: how many it shows cut at its edges (a row it hides whole
    /// does not count), and whether the focused row
    /// is whole and in sight.
    const drawn = async (page: Page) => {
      await settled(page);
      return page.evaluate(
        () =>
          new Promise<Record<string, unknown>>((resolve) =>
            window.cmuxPaintFrame().then(() =>
              window.cmuxPaintFrame().then(() => {
                const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
                const box = list.getBoundingClientRect();
                const shows = (el: Element) => {
                  const r = el.getBoundingClientRect();
                  return (
                    getComputedStyle(el).visibility !== "hidden" &&
                    getComputedStyle(el).opacity !== "0" &&
                    r.bottom > box.top + 1 &&
                    r.top < box.bottom - 1
                  );
                };
                const whole = (r: DOMRect) => r.top >= box.top - 1 && r.bottom <= box.bottom + 1;
                const parts = [...list.querySelectorAll<HTMLElement>(".acpmux-queued")];
                // A row whose text runs out of it (over the next row) is cut too.
                const spills = (el: Element) =>
                  [...el.querySelectorAll(".acpmux-queued-text")].some(
                    (text) => text.getBoundingClientRect().bottom > el.getBoundingClientRect().bottom + 1,
                  );
                const cut = parts.filter(
                  (el) => shows(el) && (!whole(el.getBoundingClientRect()) || spills(el)),
                ).length;
                const focused = document.activeElement as HTMLElement;
                const row = focused.closest<HTMLElement>(".acpmux-queued");
                resolve({
                  cut,
                  focusedWhole: row ? shows(row) && whole(row.getBoundingClientRect()) : true,
                });
              }),
            ),
          ),
      );
    };
    const clean = { cut: 0, focusedWhole: true };

    test("an opened queue with a two-line row shows whole rows only, no row under another (capture, 2026-10-15)", async () => {
      // The capture at 436917b: opened, a two-line first row left a sliver of row 3 over Show less,
      // and after ↑↑↑ row 5 drew over the pinned "Queued" header.
      const long = "words that wrap across the row ".repeat(12);
      const page = await openChat([long, "two", "three", "four", "five", "six", "seven", "eight"]);
      await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
      await page.locator(".acpmux-queue-fold").focus();
      await page.keyboard.press("Enter");
      await page.waitForFunction(() => document.querySelectorAll(".acpmux-queued").length === 8);
      expect(await drawn(page)).toEqual(clean);
      for (let i = 8; i >= 1; i--) {
        await page.keyboard.press("ArrowUp");
        expect({ i, ...(await drawn(page)), cut: 0 }).toEqual({ i, ...clean });
      }
      for (let i = 2; i <= 8; i++) {
        await page.keyboard.press("ArrowDown");
        expect({ i, ...(await drawn(page)), cut: 0 }).toEqual({ i, ...clean });
      }
      await page.close();
    });

    test("opening the queue lands at its top: row 1 in sight, nothing blanked (capture, 2026-10-15)", async () => {
      // The capture at f1a737b: the first frame after ↑ then Return showed rows 2-5, the header and
      // row 1 scrolled away, and a blank band where rows were not drawn.
      const long = "words that wrap across the row ".repeat(12);
      const names = ["fruits", "vegetables", "rivers", "birds", "trees", "planets", "colors"];
      const page = await openChat([long, ...names.map((name) => `then name three ${name}.`)]);
      await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
      await page.locator(".acpmux-queue-fold").focus();
      await page.keyboard.press("Enter");
      await page.waitForFunction(() => document.querySelectorAll(".acpmux-queued").length === 8);
      // Past any snap or scroll that settles after the first frames: no animation left running and
      // the list's scroll position held over three painted frames.
      await page.evaluate(async () => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        const finite = () =>
          document.getAnimations().filter((animation) => animation.effect?.getComputedTiming().endTime !== Infinity);
        for (let tries = 0; tries < 20; tries++) {
          await Promise.all(finite().map((animation) => animation.finished.catch(() => undefined)));
          await new Promise<void>((resolve) => {
            let last = -1;
            let still = 0;
            window.cmuxAfterPaint(() => {
              still = list.scrollTop === last ? still + 1 : 0;
              last = list.scrollTop;
              if (still < 2) return true;
              resolve();
              return false;
            });
          });
          if (finite().every((animation) => animation.playState !== "running")) return;
        }
      });
      const top = await page.evaluate(() => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        const box = list.getBoundingClientRect();
        const inSight = (el: Element | null) => {
          const r = el?.getBoundingClientRect();
          return !!r && r.top >= box.top - 1 && r.bottom <= box.bottom + 1;
        };
        return {
          scrollTop: list.scrollTop,
          row1: inSight(list.querySelector('[data-prompt-id="q-1"]')),
          blanked: [...list.querySelectorAll("li")].filter((li) => getComputedStyle(li).opacity === "0").length,
        };
      });
      expect(top).toEqual({ scrollTop: 0, row1: true, blanked: 0 });
      await page.close();
    });

    test("a folded queue with a long row opened shows only whole rows above the fold (capture, 2026-10-15)", async () => {
      // The capture at 436917b: the first row opened whole, and row 2 showed as a sliver above the fold.
      // Lengths from three lines to six, so row 2 meets the list's edge at some of them.
      for (const lines of [2, 3, 4, 5, 6]) {
        const long = "after the story, check three things in this chat and answer each in one short line ".repeat(
          lines,
        );
        const page = await openChat([
          long,
          "then name three fruits.",
          "three",
          "four",
          "five",
          "six",
          "seven",
          "eight",
        ]);
        await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
        await page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text').click();
        await page.locator('.acpmux-queued[data-prompt-id="q-1"] .acpmux-queued-text[data-open]').waitFor();
        // The list keeps its height while the pointer that opened the row is on it (the test
        // below), and fits whole rows again once it leaves.
        await page.mouse.move(4, 4);
        expect({ lines, ...(await drawn(page)) }).toEqual({ lines, ...clean });
        await page.close();
      }
    });

    /// Opens an eight-prompt queue with a click on its fold.
    async function openedQueue(): Promise<Page> {
      const page = await openChat(["one", "two", "three", "four", "five", "six", "seven", "eight"]);
      await page.locator(".acpmux-queue-fold").click();
      await page.waitForFunction(() => document.querySelectorAll(".acpmux-queued").length === 8);
      await settled(page);
      return page;
    }
    /// Where the opened list rests once any snap or scroll settles: at its end or not, and whether
    /// its last row shows whole. Settled is ten painted frames running with no scroll event on the
    /// list and no animation running, so a snap back (a scroll that ends and then moves again)
    /// starts the count over and is read where it lands.
    const resting = (page: Page) =>
      page.evaluate(async () => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        let moved = true;
        const mark = () => (moved = true);
        list.addEventListener("scroll", mark);
        list.addEventListener("scrollend", mark);
        await new Promise<void>((resolve) => {
          let still = 0;
          let frames = 0;
          window.cmuxAfterPaint(() => {
            const running = document
              .getAnimations()
              .some(
                (animation) =>
                  animation.playState === "running" && animation.effect?.getComputedTiming().endTime !== Infinity,
              );
            still = moved || running ? 0 : still + 1;
            moved = false;
            if (still < 10 && ++frames < 600) return true;
            resolve();
            return false;
          });
        });
        list.removeEventListener("scroll", mark);
        list.removeEventListener("scrollend", mark);
        const box = list.getBoundingClientRect();
        const last = [...list.querySelectorAll(".acpmux-queued")].at(-1)!.getBoundingClientRect();
        return {
          atEnd: list.scrollTop >= list.scrollHeight - list.clientHeight - 1,
          lastWhole: last.top >= box.top - 1 && last.bottom <= box.bottom + 1,
        };
      });

    test("an opened queue scrolled to its end stays there, its last row whole (Leo, 2026-10-20)", async () => {
      // Leo: the queue "scrolls to the bottom then shoots back up", and the last row is cut off.
      // Every row snapped its top to the list's, and the list's end is no row's top.
      const page = await openedQueue();
      const box = (await page.locator(".acpmux-composer-queue").boundingBox())!;
      await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
      await page.mouse.wheel(0, 2000);
      expect(await resting(page)).toEqual({ atEnd: true, lastWhole: true });
      await page.locator(".acpmux-composer-queue").evaluate((list) => (list.scrollTop = 0));
      await page.locator(".acpmux-composer-queue").evaluate((list) => (list.scrollTop = list.scrollHeight));
      expect(await resting(page)).toEqual({ atEnd: true, lastWhole: true });
      await page.close();
    });

    /// Rests the opened list half a row down, so its bottom edge cuts row 4, and returns the middle
    /// of the shown part of that row's control that `control` selects.
    async function cutRowAction(page: Page, control: string) {
      return page.evaluate((control) => {
        const list = document.querySelector<HTMLElement>(".acpmux-composer-queue")!;
        const rows = [...list.querySelectorAll<HTMLElement>(".acpmux-queued")];
        list.scrollTop = rows[0].getBoundingClientRect().height / 2;
        const box = list.getBoundingClientRect();
        const cut = rows.find((row) => {
          const rect = row.getBoundingClientRect();
          return rect.top < box.bottom - 2 && rect.bottom > box.bottom + 1;
        })!;
        const button = cut.querySelector<HTMLElement>(control)!.getBoundingClientRect();
        return {
          id: cut.dataset.promptId!,
          x: button.left + button.width / 2,
          y: (button.top + Math.min(button.bottom, box.bottom)) / 2,
        };
      }, control);
    }

    test("Remove and Edit on a row the list's edge cuts do what they say (Leo, 2026-10-20)", async () => {
      // The press focused the row, which scrolled the list to show it whole before the release: the
      // click landed on another row or none.
      const page = await openedQueue();
      const remove = await cutRowAction(page, '[data-action="delete"]');
      await page.mouse.click(remove.x, remove.y);
      await page.waitForFunction((id) => !document.querySelector(`.acpmux-queued[data-prompt-id="${id}"]`), remove.id, {
        timeout: 5_000,
      });
      expect(edits).toEqual([{ op: "remove", promptId: remove.id }]);

      // Edit message is in the row's right-click menu: a right-click on the cut row's text must open
      // that row's menu. The removal re-fits the list, so it first rests at its new height.
      await settled(page);
      const edit = await cutRowAction(page, ".acpmux-queued-text");
      await page.mouse.click(edit.x, edit.y, { button: "right" });
      await page.getByRole("menuitem", { name: /Edit message/ }).click();
      const field = page.locator(`.acpmux-queued[data-prompt-id="${edit.id}"] textarea`);
      await field.waitFor({ timeout: 5_000 });
      await page.keyboard.press("ControlOrMeta+a");
      await page.keyboard.type("edited");
      await page.keyboard.press("Enter");
      await page.waitForFunction(
        (id) =>
          document.querySelector(`.acpmux-queued[data-prompt-id="${id}"] .acpmux-queued-text`)?.textContent ===
          "edited",
        edit.id,
        { timeout: 5_000 },
      );
      expect(edits).toEqual([
        { op: "remove", promptId: remove.id },
        { op: "update", promptId: edit.id, text: "edited" },
      ]);
      await page.close();
    });

    test("sending the next prompt keeps the fold's count right; a move into the fold opens it", async () => {
      const page = await openChat(PROMPTS);
      await page.locator(".acpmux-queue-fold").waitFor({ timeout: 10_000 });
      const row = page.locator('.acpmux-queued[data-prompt-id="q-1"]');
      await row.hover();
      await row.getByRole("button", { name: "Steer" }).click();
      await page.waitForFunction(() => !document.querySelector('.acpmux-queued[data-prompt-id="q-1"]'));
      expect(await shown(page)).toEqual({ rows: ["two", "three"], fold: "3 more queued (false)" });

      // ⌥↓ on the last row shown moves it into the folded part: the list opens, and it keeps focus.
      await page.locator('.acpmux-queued[data-prompt-id="q-3"]').focus();
      expect(await focused(page)).toBe("q-3");
      await page.keyboard.press("Alt+ArrowDown");
      await page.waitForFunction(
        () => document.querySelectorAll(".acpmux-queued .acpmux-queued-text")[2]?.textContent === "three",
      );
      await page.waitForFunction(() => (document.activeElement as HTMLElement | null)?.dataset.promptId === "q-3");
      expect({ edits, ...(await shown(page)) }).toEqual({
        edits: [
          { op: "send_now", promptId: "q-1" },
          { op: "move", promptId: "q-3", index: 2 },
        ],
        rows: ["two", "four", "three", "five", "six"],
        fold: "Show less (true)",
      });
      await page.close();
    });
  });

  test("every pending prompt appears in transcript order with its full text", async () => {
    const long = "a prompt that wraps across many lines\n".repeat(22).trimEnd();
    const page = await openChat([long, ...PROMPTS.slice(1)]);
    const list = page.locator(".acpmux-scroll .acpmux-transcript-queue");
    await list.waitFor();
    expect(await pendingIds(page)).toEqual(PROMPTS.map((_, index) => `q-${index + 1}`));
    expect(await page.locator(".acpmux-composer .acpmux-queued, .acpmux-queue-fold").count()).toBe(0);
    const text = pending(page, "q-1").locator(".acpmux-queued-text");
    await page.waitForFunction(
      (expected) =>
        document.querySelector('.acpmux-transcript-queue [data-prompt-id="q-1"] .acpmux-queued-text')?.textContent ===
        expected,
      long,
    );
    expect(await text.textContent()).toBe(long);
    expect(await text.evaluate((el) => el.clientHeight)).toBeGreaterThan(45);
    expect(await pending(page, "q-1").locator(".acpmux-queued-status").textContent()).toBe("Queued");
    await page.close();
  });

  test("the prompt is visible in the painted frame in which the composer clears", async () => {
    const page = await openChat(["one"]);
    await page.locator(".acpmux-composer-prompt").click();
    await page.keyboard.type("queued immediately");
    await page.evaluate(() => {
      (window as { cmuxDevPersistMs?: number }).cmuxDevPersistMs = 400;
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

  test("an annotation-only Gemini prompt keeps its note through edit and Stop & send", async () => {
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
    await row.getByRole("button", { name: "1 annotation" }).click();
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
    expect(parseAnnotatedPrompt(edits[0]?.text)).toMatchObject({ request: "Add an example", annotations });
    await row.hover();
    await row.getByRole("button", { name: "Stop & send" }).click();
    await row.waitFor({ state: "detached" });
    const sent = page.locator(".acpmux-scroll .cv-user", { hasText: "Add an example" });
    await sent.waitFor();
    expect(await sent.getByRole("button", { name: "1 annotation" }).count()).toBe(1);
    expect(edits.at(-1)).toEqual({ op: "steer", promptId: "q-1" });
    await page.close();
  });

  test("a prompt delivered before dequeue appears once and remaining controls use queue order", async () => {
    const page = await openChat(["first pending", "second pending", "third pending"]);
    queue = queue.filter((entry) => entry.promptId !== "q-1");
    event(lastSocket!, "user_message", { text: "first pending", promptId: "q-1", turnId: "turn-2" });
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

  test("acpmux subagent retries stay out of the person's pending prompts", async () => {
    const page = await openChat([
      "one",
      'Your subagent "Cap context cost" (agent id af0cbece62b15d0e1) failed on a transient upstream error (529 overloaded). Resume it with SendMessage to "af0cbece62b15d0e1".',
    ]);
    expect(await pendingIds(page)).toEqual(["q-1"]);
    await page.close();
  });
});
