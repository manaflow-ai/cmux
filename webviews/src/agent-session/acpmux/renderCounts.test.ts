import { afterAll, describe, expect, test } from "bun:test";
import { act, createElement, memo, useState } from "react";
import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";

// Loaded with a document in place, since this file installs its DOM per test (import-order-lint).
const { INPUT_GRACE_MS, installRenderHook, RenderTally, SHIFT_PX, ShiftSampler, startRenderCounts } =
  await importWithDom(() => import("./renderCounts"));

// The hook must be in place before react-dom loads, so react-dom is imported after it here, as main.tsx does.
installRenderHook();
const { createRoot } = await importWithDom(() => import("react-dom/client"));

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
afterAll(() => {
  delete (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT;
});

/** Puts a global back as it was: deleted when it was not there. */
function restore(scope: Record<string, unknown>, key: string, value: unknown) {
  if (value === undefined) delete scope[key];
  else scope[key] = value;
}

describe("rerender counts", () => {
  test("counts re-renders by component and skips a memoized subtree that bailed out", async () => {
    const { Window } = await import("happy-dom");
    const window = new Window();
    const scope = globalThis as Record<string, unknown>;
    const saved = { document: scope.document, window: scope.window };
    scope.document = window.document;
    scope.window = window;
    try {
      let bump = () => {};
      function Leaf() {
        return createElement("span", { className: "leaf" }, "x");
      }
      const Still = memo(function Still() {
        return createElement(Leaf);
      });
      function Ticker() {
        const [n, setN] = useState(0);
        bump = () => setN((v) => v + 1);
        return createElement("div", { className: "ticker" }, createElement(Leaf), createElement(Still), String(n));
      }
      const host = window.document.createElement("div");
      window.document.body.appendChild(host);
      const root = createRoot(host as unknown as Element);
      await act(async () => root.render(createElement(Ticker)));
      const counts = startRenderCounts();
      expect(counts.installed).toBe(true);
      await act(async () => bump());
      await act(async () => bump());
      const report = counts.stop();
      expect(report.commits).toBe(2);
      expect(report.mounts).toBe(0);
      const byName = Object.fromEntries(report.top.map((row) => [row.component, row.renders]));
      expect(byName).toEqual({ Ticker: 2, Leaf: 2 });
      expect(report.minified).toBe(false);
      // Stopped: later commits count nowhere.
      await act(async () => bump());
      expect(counts.stop().commits).toBe(2);
      await act(async () => root.unmount());
    } finally {
      await settleReact();
      restore(scope, "document", saved.document);
      restore(scope, "window", saved.window);
      await window.happyDOM.close();
    }
  });

  test("a memo with its own compare that bailed out counts no mount and no render under it; one that draws still counts", async () => {
    // RowContent and RowFrame are memo(fn, compare): React gives those a MemoComponent fiber around the
    // inner one. A bailed-out wrapper keeps the inner fiber it mounted, whose `alternate` is still null
    // until it draws again; the walk read that as a mount and counted the row's whole subtree each commit
    // (a 17-row chat read 2,939 mounts in 15 s with nothing mounting).
    const { Window } = await import("happy-dom");
    const window = new Window();
    const scope = globalThis as Record<string, unknown>;
    const saved = { document: scope.document, window: scope.window };
    scope.document = window.document;
    scope.window = window;
    try {
      let bump = () => {};
      function Leaf() {
        return createElement("span", { className: "leaf" }, "x");
      }
      function Body() {
        return createElement("p", null, createElement(Leaf), createElement(Leaf));
      }
      const Row = memo(
        function Row() {
          return createElement(Body);
        },
        () => true,
      );
      const Redrawn = memo(
        function Redrawn() {
          return createElement(Leaf);
        },
        () => false,
      );
      function Ticker() {
        const [n, setN] = useState(0);
        bump = () => setN((v) => v + 1);
        return createElement("div", null, createElement(Row), createElement(Row), createElement(Redrawn), String(n));
      }
      const host = window.document.createElement("div");
      window.document.body.appendChild(host);
      const root = createRoot(host as unknown as Element);
      await act(async () => root.render(createElement(Ticker)));
      const counts = startRenderCounts();
      await act(async () => bump());
      await act(async () => bump());
      const report = counts.stop();
      expect(report.commits).toBe(2);
      expect(report.mounts).toBe(0);
      expect(Object.fromEntries(report.top.map((row) => [row.component, row.renders]))).toEqual({
        Ticker: 2,
        Redrawn: 2,
        Leaf: 2,
      });
      await act(async () => root.unmount());
    } finally {
      restore(scope, "document", saved.document);
      restore(scope, "window", saved.window);
      await window.happyDOM.close();
    }
  });

  test("a minified name carries the element the component draws", () => {
    const tally = new RenderTally();
    const span = { tagName: "DIV", getAttribute: (name: string) => (name === "class" ? "acpmux-row tool" : null) };
    function y() {}
    const host = {
      tag: 5,
      type: "div",
      elementType: "div",
      flags: 0,
      child: null,
      sibling: null,
      alternate: null,
      stateNode: span,
    };
    const component = { tag: 0, type: y, elementType: y, flags: 1, child: host, sibling: null, alternate: null };
    tally.commit({ tag: 3, type: null, elementType: null, flags: 0, child: component, sibling: null, alternate: null });
    const report = tally.report();
    expect(report.top[0]).toEqual({ component: "y <div.acpmux-row>", renders: 1, mounts: 1 });
    expect(report.minified).toBe(true);
  });
});

describe("sampled layout shifts", () => {
  function fake() {
    let now = 0;
    let positions: { key: string; what: string; top: number }[] = [];
    let input: () => void = () => {};
    const sampler = new ShiftSampler({
      now: () => now,
      positions: () => positions,
      onInput(listener) {
        input = listener;
        return () => {
          input = () => {};
        };
      },
    });
    return {
      sampler,
      at(ms: number, next: typeof positions) {
        now = ms;
        positions = next;
        sampler.frame();
      },
      input: () => input(),
    };
  }

  test("a row that moved with no input counts; a new row, a small move and a move after input do not", () => {
    const page = fake();
    page.at(0, [{ key: "row:a", what: "tool", top: 0 }]);
    page.at(16, [
      { key: "row:a", what: "tool", top: SHIFT_PX - 1 },
      { key: "row:b", what: "message", top: 100 },
    ]);
    page.at(32, [
      { key: "row:a", what: "tool", top: 40 },
      { key: "row:b", what: "message", top: 100 },
    ]);
    page.input();
    page.at(48, [{ key: "row:a", what: "tool", top: 200 }]);
    page.at(48 + INPUT_GRACE_MS, [{ key: "row:a", what: "tool", top: 200 }]);
    const report = page.sampler.stop();
    expect(report).toEqual({
      source: "sampled",
      count: 1,
      max_px: 33,
      frames: 1,
      top: [{ what: "tool", count: 1, max_px: 33 }],
    });
  });
});
