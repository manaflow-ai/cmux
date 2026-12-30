// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "CustomEvent",
  "MutationObserver",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv() {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis;
  Object.assign(globalThis, {
    window: win,
    document: dom.window.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    MutationObserver: win.MutationObserver,
  });
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 19Z", () => {
  test(
    "foldWorkflows, history/model, defaultChoice, comments/labels, and protocol/errors preserve exact behavior",
    async () => {
      const env = createDomEnv();
      try {
        const workflows = await importWithDom(() => import("../src/agent-session/acpmux/summary/foldWorkflows"));
        const history = await importWithDom(() => import("../src/pages/history/model"));
        const choice = await importWithDom(() => import("../src/agent-session/acpmux/defaultChoice"));
        const labels = await importWithDom(() => import("../src/comments/labels"));
        const errors = await importWithDom(() => import("../src/protocol/errors"));

        const adapt = workflows.createWorkflowAdapter();
        const emptyA = adapt([], "sess-1");
        const emptyB = adapt([], "sess-1");
        expect(emptyA).toEqual([]);
        expect(emptyB).toBe(emptyA);

        const now = new Date(2026, 6, 15, 14, 30, 0).getTime();
        const dayStart = history.localDayStart(now);
        expect(new Date(dayStart).getHours()).toBe(0);
        const entry = {
          id: "e1",
          kind: "page" as const,
          title: "Example",
          url: "https://example.com/docs",
          at_ms: now,
          available: true,
        };
        expect(history.rowTime(entry, "en-US")).toContain("2:30");
        expect(history.menuItems(entry).length).toBe(5);
        expect(
          history.groupTitle(
            { id: `day:${dayStart}`, at_ms: dayStart, entries: [entry] },
            "day",
            (k) => k,
            "en-US",
            now,
          ),
        ).toBe("Today");

        const t = (key: string, vars?: Record<string, string | number>) =>
          vars ? `${key}:${JSON.stringify(vars)}` : key;
        expect(choice.modelIdName("claude-opus-4-5-20251001", t as never)).toBe("Opus 4.5");
        expect(choice.modelIdName("claude/claude-sonnet-4-5[1m]", t as never)).toContain("Sonnet 4.5");
        expect(choice.ownModelName("claude-opus-4-5[effort=high]", "claude-opus-4-5")).toBeUndefined();
        expect(choice.ownModelName("claude-opus-4-5", "Opus Custom")).toBe("Opus Custom");

        expect(labels.fillCommentLabel("Plain text", { pr: "acme/app#1" })).toBe("Plain text");
        expect(labels.fillCommentLabel("Posted to {pr} ({missing})", { pr: "acme/app#1" })).toBe(
          "Posted to acme/app#1 ({missing})",
        );
        expect(labels.resolveCommentLabels({ labels: { comments: "Notes" } }).comments).toBe("Notes");

        const err = errors.ProtocolError.fromIssues(errors.ProtocolErrorCode.invalidParams, "bad params", [
          { path: "/a", message: "missing" },
          { path: "", message: "invalid" },
        ]);
        expect(err.message).toBe("bad params: /a: missing; /: invalid");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
