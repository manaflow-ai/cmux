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

describe("Webviews Runtime Perf Wave 6D hot-path parity", () => {
  test("sameShallowList, sentWords, supportsHandoff, and density.toJSON preserve exact behavior", async () => {
    const env = setupDom();
    try {
      const [{ sameShallowList }, { sentWords }, { supportsHandoff, HANDOFF_OPS }, { toJSON }] = await importWithDom(
        () =>
          Promise.all([
            import("../src/agent-session/acpmux/pane/rowsStore"),
            import("../src/agent-session/acpmux/computerUse/computerUseState"),
            import("../src/agent-session/acpmux/handoff/protocol"),
            import("../src/pages/settings/density"),
          ]),
      );

      expect(sameShallowList([{ a: 1, b: "x" }], [{ a: 1, b: "x" }])).toBe(true);
      expect(sameShallowList([{ a: 1 }], [{ a: 1, b: 2 }])).toBe(false);
      expect(sameShallowList([{ a: undefined }], [{ b: 1 }])).toBe(false);

      expect(sentWords("hello", [])).toBe("hello");
      expect(
        sentWords("hello", [
          { id: "1", kind: "pasted", name: "p1", mimeType: "text/plain", size: 3, text: "foo" },
          { id: "2", kind: "link", name: "f", mimeType: "", size: 0, path: "/a" },
          { id: "3", kind: "pasted", name: "p2", mimeType: "text/plain", size: 3, text: "bar" },
        ]),
      ).toBe("hello\n\nfoo\n\nbar");

      expect(supportsHandoff(null)).toBe(false);
      const ops = Object.values(HANDOFF_OPS);
      expect(supportsHandoff({ _meta: { acpmux: { operations: ops } } })).toBe(true);

      const emptyTokens = toJSON({ id: "d1", name: "D1", level: 0, tokens: {} });
      expect("tokens" in emptyTokens).toBe(false);
      const withTokens = toJSON({ id: "d1", name: "D1", level: 0, tokens: { "--x": 12 } });
      expect(withTokens.tokens).toEqual({ "--x": 12 });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("accountLabels empty-record collapse and opticalRowFit viewBox formatting preserve exact parity", async () => {
    const env = setupDom();
    try {
      const [{ setAccountLabel, getAccountLabels }, { opticalRowFit }] = await importWithDom(() =>
        Promise.all([
          import("../src/pages/shared/accountLabels"),
          import("../src/agent-session/acpmux/icons/opticalFit"),
        ]),
      );

      setAccountLabel("acc-1", "Work");
      expect(getAccountLabels()["acc-1"]).toBe("Work");
      setAccountLabel("acc-1", "");
      expect(getAccountLabels()["acc-1"]).toBeUndefined();

      const fitted = opticalRowFit([{ op: "stroke", d: "M 4 4 L 20 20", w: 2 }]);
      expect(typeof fitted.viewBox).toBe("string");
      expect(fitted.viewBox.split(" ")).toHaveLength(4);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
