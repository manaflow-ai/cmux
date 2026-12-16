// A pending command's ask draws as one ask card (Unified C2, Lucas 2026-11-29 lab
// outputs/2026-11-29-permission-menus): 12px over and under and 14px at the sides; the header says what
// the call does; the command whole, wrapped, in the regular-weight monospace face, in a recessed well
// that scrolls past 136px; no folder line and no scope line; then 28px answers, Deny at the leading edge,
// Always Allow and Allow at the trailing edge, under the well. Before it, the ask was one quiet row
// (Leo 2026-10-14), and before that a card with the command as a large bold title.
//
// The whole card shows in the pane's bottom stack: the first build drew a flex fieldset there that
// WebKit, the app's engine, collapsed to a 15px strip with the command and answers cut off.
//
// Real Chromium and WebKit from Playwright; CI fails the file when they cannot launch
// (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("permission-ask-row-look.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
    await (await webkit.launch({ headless: true })).close();
  } catch {
    console.warn("permission-ask-row-look: skipping (run `bunx playwright install chromium webkit`)");
    describe.skip("permission ask row look", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers: Record<string, Browser> = {};
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    browsers.chromium = await chromium.launch({ headless: true });
    browsers.webkit = await webkit.launch({ headless: true });
  });
  afterAll(async () => {
    for (const browser of Object.values(browsers)) await browser.close();
    await vite?.close();
  });

  const command = `B=1 bun run lint --help ${"--filter=webviews/src/agent-session ".repeat(8)}`.trim();
  const state = {
    supported: true,
    ready: true,
    chatAllowance: false,
    loading: false,
    busy: false,
    groups: [
      {
        groupId: "group-1",
        sessionId: "session-1",
        turnId: "turn-1",
        revision: 1,
        state: "pending",
        decisions: ["allow_once", "allow_chat", "deny"],
        decision: null,
        items: [
          {
            permissionId: "permission-1",
            state: "pending",
            request: {
              toolCall: {
                toolCallId: "call-1",
                title: command,
                kind: "execute",
                rawInput: { command, cwd: "/Users/you/src/cmux" },
              },
            },
          },
        ],
      },
    ],
  };

  test.each(["chromium", "webkit"])(
    "%s: a long pending command shows whole in the card's well, regular-weight monospace, the answers under it",
    async (engine) => {
      const page = await browsers[engine]!.newPage({ viewport: { width: 640, height: 480 } });
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/permission-panel.html`);
      await page.waitForFunction(() => "__showPermissions" in window);
      await page.evaluate(
        (shown) => (window as unknown as { __showPermissions(state: unknown): void }).__showPermissions(shown),
        state,
      );
      await page.locator(".acpmux-permission-panel button").first().waitFor();
      const seen = await page.evaluate((text) => {
        const panel = document.querySelector<HTMLElement>(".acpmux-permission-panel")!;
        const card = panel.querySelector<HTMLElement>(".acpmux-ask-group")!;
        const cardStyle = getComputedStyle(card);
        const code = card.querySelector<HTMLElement>(".acpmux-ask-code")!;
        const codeStyle = getComputedStyle(code);
        const well = card.querySelector<HTMLElement>(".acpmux-ask-well-scroll")!;
        const wellBox = well.getBoundingClientRect();
        const answers = [...card.querySelectorAll<HTMLButtonElement>("button[data-decision]")];
        const answerBoxes = answers.map((button) => button.getBoundingClientRect());
        return {
          whole: code.textContent === text,
          mono: /mono|menlo|courier/i.test(codeStyle.fontFamily),
          weight: Number(codeStyle.fontWeight),
          wraps: well.scrollWidth <= well.clientWidth + 1,
          wellMax: getComputedStyle(well).maxHeight,
          pad: [cardStyle.paddingTop, cardStyle.paddingRight, cardStyle.paddingBottom, cardStyle.paddingLeft],
          lines: card.querySelectorAll(".acpmux-ask-note, .acpmux-ask-scope, .acpmux-permission-scope").length,
          order: answers.map((button) => button.dataset.decision),
          answerHeights: answerBoxes.map((box) => Math.round(box.height)),
          answersUnderWell: answerBoxes.every((box) => box.top >= wellBox.bottom),
          oneRow: new Set(answerBoxes.map((box) => Math.round(box.top))).size === 1,
          panelScrolls: panel.scrollHeight > panel.clientHeight + 1,
        };
      }, command);
      expect(seen.whole).toBe(true);
      expect(seen.mono).toBe(true);
      expect(seen.weight).toBeLessThanOrEqual(400);
      expect(seen.wraps).toBe(true);
      expect(seen.wellMax).toBe("136px");
      expect(seen.pad).toEqual(["12px", "14px", "12px", "14px"]);
      expect(seen.lines).toBe(0);
      expect(seen.order).toEqual(["deny", "allow_chat", "allow_once"]);
      expect(seen.answerHeights).toEqual([28, 28, 28]);
      expect(seen.answersUnderWell).toBe(true);
      expect(seen.oneRow).toBe(true);
      expect(seen.panelScrolls).toBe(false);
      await page.close();
    },
  );

  // The app's WebKit treats the bottom stack's flexed height as definite and resolved the panel's
  // 45% cap against it: the stack is the panel's own height, so a lone ask showed under half of
  // itself (the row cut through its answers, the scope note hidden; a capture mini, 2026-10-14).
  // Unified C2 keeps the check on the ask card.
  // Playwright's engines leave that height indefinite, so the test pins the stack to its laid-out
  // height, the size WebKit resolves against.
  test.each(["chromium", "webkit"])("%s: the whole ask shows when the stack's height is definite", async (engine) => {
    const page = await browsers[engine]!.newPage({ viewport: { width: 640, height: 480 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/test/browser/permission-panel.html`);
    await page.waitForFunction(() => "__showPermissions" in window);
    await page.evaluate(
      (shown) => (window as unknown as { __showPermissions(state: unknown): void }).__showPermissions(shown),
      state,
    );
    await page.locator(".acpmux-permission-panel button").first().waitFor();
    const seen = await page.evaluate(() => {
      const stack = document.querySelector<HTMLElement>(".acpmux-asks-stack")!;
      stack.style.height = `${stack.getBoundingClientRect().height}px`;
      const panel = document.querySelector<HTMLElement>(".acpmux-permission-panel")!;
      const card = panel.firstElementChild as HTMLElement;
      return {
        panelScrolls: panel.scrollHeight > panel.clientHeight + 1,
        cardShown: panel.getBoundingClientRect().bottom >= card.getBoundingClientRect().bottom - 1,
      };
    });
    expect(seen).toEqual({ panelScrolls: false, cardShown: true });
    await page.close();
  });
});
