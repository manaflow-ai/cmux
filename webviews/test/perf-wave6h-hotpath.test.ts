import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 6H hot-path parity", () => {
  test("contextCardModel, paneViewStore, and apps/wire preserve exact parity", async () => {
    const env = setupDom();
    try {
      const [{ contextSegments, compactBreakdownRows }, { viewStore }, { fromListing }] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/contextCardModel"),
          import("../src/agent-session/acpmux/paneViewStore"),
          import("../src/pages/apps/wire"),
        ]),
      );

      expect(contextSegments(60, 100, 20)).toEqual([
        { kind: "setup", tokens: 20, percent: 20 },
        { kind: "conversation", tokens: 40, percent: 40 },
      ]);
      expect(contextSegments(120, 100)).toEqual([{ kind: "used", tokens: 120, percent: 100 }]);
      expect(
        compactBreakdownRows({
          lists: [],
          rows: [
            { kind: "used", name: "System prompt", tokens: 100, share: 10 },
            { kind: "used", name: "Messages", tokens: 200, share: 20 },
            { kind: "used", name: "MCP tools", tokens: 150, share: 15 },
            { kind: "free", name: "Free", tokens: 550, share: 55 },
          ],
        }),
      ).toEqual([
        { name: "messages", group: "messages", tokens: 200, share: 20, tone: 0 },
        { name: "tools", group: "tools", tokens: 150, share: 15, tone: 1 },
        { name: "system", group: "system", tokens: 100, share: 10, tone: 2 },
      ]);

      const store = viewStore<string | undefined>("init");
      let wakes = 0;
      const stop = store.subscribe(() => {
        wakes += 1;
      }, "v1");
      store.set(undefined, "v1");
      expect(store.get("v1")).toBeUndefined();
      store.reset();
      expect(store.get("v1")).toBe("init");
      expect(wakes).toBe(2);
      stop();

      const app = fromListing({
        app: "demo",
        name: "Demo",
        summary: "Summary",
        tagline: "  Short line  ",
        publisher: "cmux",
        tier: "verified",
        version: "1.0.0",
        icon: { symbol: "star" },
        categories: ["tools"],
        hide_only: false,
        install: null,
        repository: "https://example.com/repo",
        path: "",
      });
      expect(app.tagline).toBe("Short line");
      expect(app.repository).toBe("https://example.com/repo");
      expect("path" in app).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("CookieBackups wrapTab wraps focus between first and last tabbable elements in O(N)", async () => {
    const env = setupDom();
    try {
      const { wrapTab } = await importWithDom(() => import("../src/pages/history/CookieBackups"));
      const dialog = env.dom.window.document.createElement("div");
      const first = env.dom.window.document.createElement("button");
      const mid = env.dom.window.document.createElement("button");
      const last = env.dom.window.document.createElement("button");
      dialog.append(first, mid, last);
      env.dom.window.document.body.append(dialog);

      last.focus();
      let prevented = false;
      wrapTab(
        dialog as unknown as HTMLElement,
        {
          key: "Tab",
          shiftKey: false,
          metaKey: false,
          ctrlKey: false,
          altKey: false,
          preventDefault() {
            prevented = true;
          },
        } as unknown as import("react").KeyboardEvent,
      );
      expect(prevented).toBe(true);
      expect(env.dom.window.document.activeElement).toBe(first);

      prevented = false;
      wrapTab(
        dialog as unknown as HTMLElement,
        {
          key: "Tab",
          shiftKey: true,
          metaKey: false,
          ctrlKey: false,
          altKey: false,
          preventDefault() {
            prevented = true;
          },
        } as unknown as import("react").KeyboardEvent,
      );
      expect(prevented).toBe(true);
      expect(env.dom.window.document.activeElement).toBe(last);
      dialog.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
