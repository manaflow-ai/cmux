// l10n-allow-file: test fixture prompts, replies and file text, not shipped UI.
// A finished turn's Edited files card (cx-ncc.82, Claude parity). The card's header shows the turn's
// +/- totals as plain counts, with no View changes beside them and no hover link in their place
// (Leo, 2026-11-22: "we can support both or one, but stop making it look so stupid"); a file
// row opens its diff inline, and that diff's Open in Changes icon opens the turn's diff in a tab
// beside the chat (agent-pane-changes-tab.test.ts covers the tab). The page is the pane's dev entry with its browser host, talking
// JSON-RPC to a stand-in acpmux daemon.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-edited-side.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-edited-side: skipping (run `bunx playwright install chromium`)");
    describe.skip("edited side", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const CHAT = "0190a000-0000-7000-8000-0000000000c1";
  const START = Date.UTC(2026, 9, 11, 9, 0, 0);
  const update = (update: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update },
  });
  const say = (text: string) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
  type Step = [dir: string, kind: string, msg: Record<string, unknown>];
  const edit = (id: string, path: string, oldText: string, newText: string): Step[] => [
    [
      "in",
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: id,
        title: `Edit ${path}`,
        kind: "edit",
        status: "in_progress",
      }),
    ],
    [
      "in",
      "tool_call_update",
      update({
        sessionUpdate: "tool_call_update",
        toolCallId: id,
        status: "completed",
        content: [{ type: "diff", path, oldText, newText }],
      }),
    ],
  ];
  const steps: Step[] = [
    ["mux", "user_message", { text: "Add retry to the uploader" }],
    ["mux", "turn_started", {}],
    ...edit("e1", "/home/dev/uploader/src/upload.ts", "a\nb\n", "a\nretry\nb\nbackoff\n"),
    ...edit("e2", "/home/dev/uploader/README.md", "x\ny\n", "x\n"),
    ["in", "agent_message_chunk", say("Retry added to the uploader.")],
    ["mux", "turn_result", { status: "completed" }],
  ];
  const events = steps.map(([dir, kind, msg], index) => ({
    sessionId: CHAT,
    seq: index + 1,
    at: START + index * 1000,
    dir,
    kind,
    msg,
  }));
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/uploader",
    title: "Uploader retry",
    harness: "claude",
    family: "claude",
    status: "idle",
    turnCount: 1,
    updatedAt: START,
  };

  function answer(method: string): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        return { session, lastSeq: events.length, events };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: events.length };
      default:
        return null;
    }
  }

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
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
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
    await warmViteServer(vite, "/");
    browser = await chromium.launch({ headless: true });
    // A cold dev server's first load can stall in CI (agent-pane-replay.test.ts): load it here,
    // again if it stalls, so the test times only the card.
    for (let attempt = 1; ; attempt++) {
      const warm = await browser.newPage();
      try {
        await warm.goto(url(CHAT));
        await warm.getByText("Retry added to the uploader.").waitFor({ timeout: 25_000 });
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
    await daemon?.stop(true);
  });

  test("the card header shows plain totals, and a file row opens its diff inline with one Open in Changes", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await page.goto(url(CHAT));
    await page.getByText("Retry added to the uploader.").waitFor();
    const card = page.locator(".acpmux-edited");
    expect(await card.getByRole("button", { name: "View changes", exact: true }).count()).toBe(0);
    expect(await card.locator(".acpmux-review-changes:not(.acpmux-edited-open), .acpmux-edited-summary").count()).toBe(
      0,
    );
    expect(await card.locator(".acpmux-edited-actions button").count()).toBeLessThanOrEqual(1);
    expect(await card.locator(".acpmux-edited-sub .acpmux-diff-add").textContent()).toBe("+2");
    expect(await card.locator(".acpmux-edited-sub .acpmux-diff-del").textContent()).toBe("-1");
    // The totals are not a control and do not change under the pointer.
    expect(await card.locator(".acpmux-edited-sub button").count()).toBe(0);
    const counts = card.locator(".acpmux-edited-sub .acpmux-diff-counts");
    const before = await counts.evaluate((node) => [getComputedStyle(node).opacity, node.textContent]);
    await counts.hover();
    expect(await counts.evaluate((node) => [getComputedStyle(node).opacity, node.textContent])).toEqual(before);
    // One click on the card's one row stacks every file's diff inside it (Leo, 2026-11-25), each
    // with its own Open in Changes.
    const chevron = card.locator("button.acpmux-edited-chevron");
    expect(await chevron.getAttribute("aria-expanded")).toBe("false");
    expect(await card.locator(".acpmux-edited-stack").count()).toBe(0);
    await card.locator(".acpmux-edited-head").click();
    await card.locator(".acpmux-edited-stack .cv-edit-diff").first().waitFor();
    expect(await chevron.getAttribute("aria-expanded")).toBe("true");
    const diffs = await card.locator(".acpmux-edited-stack .cv-edit-diff").count();
    expect(diffs).toBeGreaterThan(0);
    expect(
      await card.locator(".acpmux-edited-stack").getByRole("button", { name: "Open in Changes", exact: true }).count(),
    ).toBe(diffs);
    await page.close();
  });

  test("the edited-file pill contains its diffs on close and after reopening", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await page.goto(url(CHAT));
    await page.getByText("Retry added to the uploader.").waitFor();
    const card = page.locator(".acpmux-edited");
    const chevron = card.locator("button.acpmux-edited-chevron");
    const stack = card.locator(".acpmux-edited-stack");
    const cardHeight = () => card.evaluate((node) => node.getBoundingClientRect().height);
    const closedHeight = await cardHeight();
    await page.addStyleTag({
      content: ".acpmux-edited-stack .cv-edit-diff__body { min-height: 1000px !important; }",
    });
    for (let cycle = 0; cycle < 2; cycle++) {
      await chevron.click();
      await stack.locator(".cv-edit-diff").first().waitFor();
      expect(await chevron.getAttribute("aria-expanded")).toBe("true");
      expect(await cardHeight()).toBeGreaterThan(closedHeight);
      const scroll = await stack.evaluate((node) => {
        const element = node as HTMLElement;
        element.scrollTop = element.scrollHeight;
        return { scrollHeight: element.scrollHeight, clientHeight: element.clientHeight, scrollTop: element.scrollTop };
      });
      expect(scroll.scrollHeight).toBeGreaterThan(scroll.clientHeight);
      expect(scroll.scrollTop).toBeGreaterThan(0);
      const fold = card.locator(".cv-fold.cv-anchored-collapse").filter({ has: page.locator(".acpmux-edited-stack") });
      const containment = await fold.evaluate((node) => {
        const open = getComputedStyle(node).contain;
        return { open };
      });
      expect(containment.open).not.toContain("paint");
      await chevron.click();
      await page.waitForFunction(() => {
        const node = document.querySelector<HTMLElement>(".acpmux-edited .cv-anchored-collapse[data-open='false']");
        return node !== null && getComputedStyle(node).contain.includes("paint");
      });
      await stack.waitFor({ state: "detached" });
      expect(await chevron.getAttribute("aria-expanded")).toBe("false");
      expect(await cardHeight()).toBe(closedHeight);
    }
    await page.close();
  });
});
