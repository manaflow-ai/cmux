// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A hidden chat lets go of its transcript's rows and draws them again, where they lay, in its first
// frame back (VirtualTranscript.tsx HIDDEN RELEASE). Goal sim-fidelity-flat-ladder (Leo: "the goal is
// infinity chats, infinity browser tabs, whatever."): each hidden chat page kept ~71 mounted rows
// (~4 MB of JS heap and ~3.7 MB of DOM and style) that nobody sees.
//
// The page hides as the app's hidden chat pages do (`visibilityState` "hidden", `visibilitychange`,
// no frame callbacks). Checked: hidden, the transcript mounts no row and marks its scroller; shown
// again, the first painted frame has the rows back with the same top row at the same offset and the
// same scroll position, for a reader scrolled up into the middle and one following the latest row;
// that frame mounts fewer rows than before the hide (only those it shows), and the rest come back after it.
// That no chat copy is written from the released transcript: chatSnapshot/live.test.ts.
// Locally: CMUX_BROWSER_TESTS=1 bun test test/agent-pane-hidden-release-anchor.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "./support/papercutChat";
import { drawnAwayScript } from "./support/drawnAwayScript";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-hidden-release-anchor.test.ts", async () => {
  setDefaultTimeout(600_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const { events, session } = papercutEvents({ turns: 40, running: false });
  const answer = (method: string): unknown => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        return { session, lastSeq: events.length, events, hasMore: false };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: events.length };
      default:
        return null;
    }
  };

  let browser: Browser | undefined;
  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string };
          if (message.id !== undefined)
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method) }));
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/", { timeoutMs: 600_000, jobs: 4 });
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Hides as a covered chat page hides: `visibilityState` reads "hidden", `visibilitychange` fires,
  /// and frame callbacks wait for the page to show. Installed before the page's scripts.
  const installHide = (page: Page) =>
    page.addInitScript(() => {
      // Release at once (VirtualTranscript.tsx ROWS_RELEASE_AFTER_MS waits 15 s): these check the release itself.
      (window as unknown as { __cmuxRowsReleaseAfterMs: number }).__cmuxRowsReleaseAfterMs = 0;
      let hidden = false;
      const raf = window.requestAnimationFrame.bind(window);
      const caf = window.cancelAnimationFrame.bind(window);
      const waiting = new Map<number, FrameRequestCallback>();
      let ids = 1 << 29;
      window.requestAnimationFrame = (run) => {
        if (!hidden) return raf(run);
        ids += 1;
        waiting.set(ids, run);
        return ids;
      };
      window.cancelAnimationFrame = (id) => {
        if (!waiting.delete(id)) caf(id);
      };
      Object.defineProperty(document, "visibilityState", {
        configurable: true,
        get: () => (hidden ? "hidden" : "visible"),
      });
      Object.defineProperty(document, "hidden", { configurable: true, get: () => hidden });
      (window as unknown as { chatnftHide: (next: boolean) => void }).chatnftHide = (next) => {
        hidden = next;
        document.dispatchEvent(new Event("visibilitychange"));
        if (!next) {
          const due = [...waiting.values()];
          waiting.clear();
          for (const run of due) raf(run);
        }
      };
    });
  const setHidden = (page: Page, hidden: boolean) =>
    page.evaluate(
      (hidden) => (window as unknown as { chatnftHide: (next: boolean) => void }).chatnftHide(hidden),
      hidden,
    );

  type Anchor = { count: number; released: boolean; scrollTop: number; top: string; offset: number };
  /// The transcript as drawn: its mounted rows, the first row whose bottom is below the scroller's
  /// top and that row's offset from it.
  const readAnchor = (): Anchor => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const rows = [...document.querySelectorAll<HTMLElement>(".acpmux-thread .acpmux-row[data-row-id]")];
    const box = scroller.getBoundingClientRect();
    const first = rows
      .map((row) => ({ row, rect: row.getBoundingClientRect() }))
      .filter(({ rect }) => rect.height > 0 && rect.bottom > box.top + 1)
      .sort((a, b) => a.rect.top - b.rect.top)[0];
    return {
      count: rows.length,
      released: scroller.hasAttribute("data-rows-released"),
      scrollTop: scroller.scrollTop,
      top: first?.row.dataset.rowId ?? "",
      offset: first ? first.rect.top - box.top : 0,
    };
  };
  /// The transcript in the first painted frame after `act`.
  const firstFrameAfter = async (page: Page, act: () => Promise<unknown>): Promise<Anchor> => {
    const frame = page.evaluate(
      () =>
        new Promise<Anchor>((resolve) => {
          const read = (window as unknown as { readAnchor: () => Anchor }).readAnchor;
          window.cmuxAfterPaint(() => {
            resolve(read());
            return false;
          });
        }),
    );
    await act();
    return frame;
  };
  const settle = (page: Page) =>
    page.evaluate(
      () =>
        new Promise<void>((resolve) => {
          let last = "";
          let still = 0;
          let frames = 0;
          window.cmuxAfterPaint(() => {
            frames++;
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const rows = document.querySelectorAll(".acpmux-thread .acpmux-row");
            const now = [scroller.scrollTop, scroller.scrollHeight, rows.length].join(",");
            still = now === last ? still + 1 : 0;
            last = now;
            if (still < 12 && frames < 600) return true;
            resolve();
            return false;
          });
        }),
    );

  async function open() {
    const page = await browser!.newPage({ viewport: { width: 980, height: 700 } });
    await installHide(page);
    await installPaintedFrames(page);
    await page.addInitScript(`window.readAnchor = ${readAnchor.toString()}`);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${PAPERCUT_CHAT}`,
    );
    await page.getByText("Answer 40:", { exact: false }).waitFor({ timeout: 120_000 });
    await settle(page);
    return page;
  }
  const read = (page: Page) => page.evaluate(() => (window as unknown as { readAnchor: () => Anchor }).readAnchor());
  /// Waits one task past the hide, as the release does (it lets the hide's own handlers read the rows).
  // fixed-wait: the release itself runs one task after the hide; the test reads the rows past that task.
  const nextTask = (page: Page) => page.evaluate(() => new Promise((resolve) => setTimeout(resolve, 20)));

  const cases: { name: string; place: (page: Page) => Promise<unknown> }[] = [
    { name: "following the latest row", place: async () => {} },
    {
      name: "scrolled up into the middle",
      place: (page) =>
        page.evaluate(() => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          scroller.scrollTop = Math.round((scroller.scrollHeight - scroller.clientHeight) * 0.45) + 7;
        }),
    },
  ];

  describe("hidden transcript release", () => {
    for (const { name, place } of cases)
      test(`${name}: hidden, no rows; shown, the same rows at the same place in the first frame`, async () => {
        const page = await open();
        await place(page);
        await settle(page);
        const before = await read(page);
        expect(before.count).toBeGreaterThan(0);
        expect(before.released).toBe(false);
        expect(before.top).not.toBe("");

        await setHidden(page, true);
        await nextTask(page);
        const hidden = await read(page);
        expect({ count: hidden.count, released: hidden.released }).toEqual({ count: 0, released: true });
        // The scroll range and position stay: the rows' measured heights outlive the rows.
        expect(Math.abs(hidden.scrollTop - before.scrollTop)).toBeLessThanOrEqual(1);

        const shown = await firstFrameAfter(page, () => setHidden(page, false));
        expect(shown.released).toBe(false);
        expect(shown.count).toBeGreaterThan(0);
        expect({ top: shown.top }).toEqual({ top: before.top });
        expect(Math.abs(shown.offset - before.offset)).toBeLessThanOrEqual(1);
        expect(Math.abs(shown.scrollTop - before.scrollTop)).toBeLessThanOrEqual(1);
        // That frame built only the rows it shows: the warm rows and the history above mount after it
        // (a 26 ms synchronous render of all of them missed the frame's vsync, settled-page bench).
        expect(shown.count).toBeLessThan(before.count);
        await settle(page);
        const after = await read(page);
        expect({ count: after.count, top: after.top }).toEqual({ count: before.count, top: before.top });
        expect(Math.abs(after.offset - before.offset)).toBeLessThanOrEqual(1);
        await page.close();
      });

    // Shown again before ROWS_RELEASE_AFTER_MS (a switch and straight back): the rows never left, so the
    // show mounts nothing. Releasing at once remounted them in every show's flushSync (~45 ms, settled-page
    // bench PROFILE=1 workspace_switch idle; snappy-bench chat_switch_paint showWork 20-28 ms p95).
    test("hidden briefly: the rows stay mounted, and the first frame back has all of them", async () => {
      const page = await open();
      const before = await read(page);
      expect(before.count).toBeGreaterThan(0);
      await page.evaluate(() => {
        (window as unknown as { __cmuxRowsReleaseAfterMs: number }).__cmuxRowsReleaseAfterMs = 60_000;
      });
      await setHidden(page, true);
      await nextTask(page);
      const hidden = await read(page);
      expect({ count: hidden.count, released: hidden.released }).toEqual({ count: before.count, released: false });
      const shown = await firstFrameAfter(page, () => setHidden(page, false));
      expect({ count: shown.count, released: shown.released, top: shown.top }).toEqual({
        count: before.count,
        released: false,
        top: before.top,
      });
      await page.close();
    });

    // A chat tab the pane stopped showing waits drawn off screen (AgentPageDrawnParking.swift): the host's
    // script makes the page read hidden, but the engine keeps drawing it, and the switch back shows the
    // last frame it drew at once. Letting go of the rows there drew the wallpaper and the composer over
    // an empty transcript, which the switch back showed before the rows came back
    // (https://github.com/manaflow-ai/cmux/issues/66573).
    test("parked drawn: every frame while away and the first frame back draw the rows", async () => {
      const page = await open();
      const before = await read(page);
      expect(before.count).toBeGreaterThan(0);

      await page.evaluate(drawnAwayScript(true));
      expect(await page.evaluate(() => document.visibilityState)).toBe("hidden");
      // Frames the parked page paints, past the task the release waits.
      const away = await page.evaluate(
        () =>
          new Promise<{ count: number; released: boolean }[]>((resolve) => {
            const read = (window as unknown as { readAnchor: () => Anchor }).readAnchor;
            const frames: { count: number; released: boolean }[] = [];
            window.cmuxAfterPaint(() => {
              const { count, released } = read();
              frames.push({ count, released });
              if (frames.length < 20) return true;
              resolve(frames);
              return false;
            });
          }),
      );
      expect(away.filter((frame) => frame.count === 0 || frame.released)).toEqual([]);
      await nextTask(page);
      const parked = await read(page);
      expect({ count: parked.count, released: parked.released, top: parked.top }).toEqual({
        count: before.count,
        released: false,
        top: before.top,
      });

      const shown = await firstFrameAfter(page, () => page.evaluate(drawnAwayScript(false)));
      expect({ released: shown.released, top: shown.top }).toEqual({ released: false, top: before.top });
      expect(shown.count).toBeGreaterThan(0);
      expect(Math.abs(shown.offset - before.offset)).toBeLessThanOrEqual(1);
      await page.close();
    });

    // Past its keep the parking lets the page go hidden for real (the engine stops drawing it): then the
    // rows go, and come back in the first frame the engine draws, before the host's own "shown" script.
    test("parked, then hidden by the engine: released, and drawn back in the engine's first frame", async () => {
      const page = await open();
      const before = await read(page);
      // The engine's own answer (Chromium's, under the host's script), which the host's script reads too.
      await page.evaluate(() => {
        const flag = window as unknown as { engineHidden: boolean };
        flag.engineHidden = false;
        Object.defineProperty(Document.prototype, "visibilityState", {
          configurable: true,
          get: () => (flag.engineHidden ? "hidden" : "visible"),
        });
      });
      await page.evaluate(drawnAwayScript(true));
      const engineHides = (hidden: boolean) =>
        page.evaluate((hidden) => {
          (window as unknown as { engineHidden: boolean }).engineHidden = hidden;
          (window as unknown as { chatnftHide: (next: boolean) => void }).chatnftHide(hidden);
        }, hidden);
      await engineHides(true);
      await nextTask(page);
      expect((await read(page)).released).toBe(true);
      const shown = await firstFrameAfter(page, () => engineHides(false));
      expect(await page.evaluate(() => document.visibilityState)).toBe("hidden");
      expect({ released: shown.released, top: shown.top }).toEqual({ released: false, top: before.top });
      expect(shown.count).toBeGreaterThan(0);
      await page.close();
    });
  });
});
