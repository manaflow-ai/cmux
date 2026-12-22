import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import {
  clearFindHighlights,
  findMatches,
  findMatchesIncremental,
  initialMatchIndex,
  paintFindHighlights,
  reconcileMatchIndex,
  resolveAnchorRowIndex,
  useChatFind,
  type ChatFind,
  type FindViewportAnchor,
} from "../src/agent-session/acpmux/conversation/chatFind";
import { noteKeptSuffix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";

const makeRow = (id: string, text: string, kind: "user" | "assistant" = "assistant"): AcpmuxRow => ({
  id,
  version: 1,
  at: 0,
  kind,
  text,
});

describe("Chat Find anchoring, match preservation, and incremental speed", () => {
  test("initialMatchIndex picks most recent at bottom, nearest on-screen/above mid-chat, and nearest below near top", () => {
    const matches = [
      { rowIndex: 10, rowId: "r-10", occurrence: 0 },
      { rowIndex: 50, rowId: "r-50", occurrence: 0 },
      { rowIndex: 50, rowId: "r-50", occurrence: 1 },
      { rowIndex: 120, rowId: "r-120", occurrence: 0 },
      { rowIndex: 300, rowId: "r-300", occurrence: 0 },
    ];
    // At bottom / no anchor -> most recent match (index 4).
    expect(initialMatchIndex(matches)).toBe(4);
    expect(initialMatchIndex(matches, 400)).toBe(4);
    // Scrolled mid-chat with viewport ending at row 60 -> last match <= 60 is (r-50, occ 1).
    expect(initialMatchIndex(matches, 60)).toBe(2);
    // Scrolled mid-chat with viewport ending at row 120 -> exact match on screen (r-120).
    expect(initialMatchIndex(matches, 120)).toBe(3);
    // Scrolled above all matches (row 5) -> nearest match below (r-10, index 0), not far bottom.
    expect(initialMatchIndex(matches, 5)).toBe(0);
    expect(initialMatchIndex([], 50)).toBe(0);
  });

  test("reconcileMatchIndex keeps the exact match identity across prepended history and streamed appends", () => {
    const pinned = { rowIndex: 50, rowId: "r-50", occurrence: 1 };
    // Older history prepends 200 rows, adding 2 older matches before r-50.
    const afterPrepend = [
      { rowIndex: 5, rowId: "old-5", occurrence: 0 },
      { rowIndex: 180, rowId: "old-180", occurrence: 0 },
      { rowIndex: 250, rowId: "r-50", occurrence: 0 },
      { rowIndex: 250, rowId: "r-50", occurrence: 1 },
      { rowIndex: 320, rowId: "r-120", occurrence: 0 },
    ];
    expect(reconcileMatchIndex(afterPrepend, pinned, 400)).toBe(3);
    expect(afterPrepend[3]).toEqual({ rowIndex: 250, rowId: "r-50", occurrence: 1 });

    // If occurrence 1 is edited away in r-50, clamp to r-50's remaining occurrence 0.
    const afterEdit = [
      { rowIndex: 5, rowId: "old-5", occurrence: 0 },
      { rowIndex: 250, rowId: "r-50", occurrence: 0 },
      { rowIndex: 320, rowId: "r-120", occurrence: 0 },
    ];
    expect(reconcileMatchIndex(afterEdit, pinned, 400)).toBe(1);
  });

  test("resolveAnchorRowIndex maps visible, fold, and merged card row IDs back to rows", () => {
    const rows = [makeRow("r-0", "a"), makeRow("r-1", "b"), makeRow("r-2", "c"), makeRow("r-3", "d")];
    const shown: AcpmuxRow[] = [
      rows[0]!,
      { id: "r-1:fold", version: 1, at: 0, kind: "activity" },
      { id: "card-2", version: 1, at: 0, kind: "activity", ended: true, merged: ["r-1", "r-2"] },
      rows[3]!,
    ];
    expect(resolveAnchorRowIndex(rows, null, shown)).toBe(3);
    expect(resolveAnchorRowIndex(rows, { rowId: "r-0", visibleRowIds: ["r-0", "r-1:fold"] }, shown)).toBe(1);
    expect(resolveAnchorRowIndex(rows, { rowId: "card-2", visibleRowIds: ["card-2"] }, shown)).toBe(2);
  });

  test("findMatchesIncremental narrows candidate rows on extending keystrokes and reuses suffix on prepend", () => {
    const rows = Array.from({ length: 400 }, (_, i) =>
      makeRow(`row-${i}`, i % 20 === 0 ? "retry loop detected" : i % 4 === 0 ? "regular output" : "plain text"),
    );

    const first = findMatchesIncremental(rows, "r");
    expect(first.scannedRows).toBe(400);
    const rowsMatchingR = new Set(first.matches.map((m) => m.rowIndex)).size;
    expect(rowsMatchingR).toBe(100);

    // Extending "r" -> "re" -> "retry" -> "retry loop" only scans prior matching rows.
    const second = findMatchesIncremental(rows, "re", first.cache);
    expect(second.scannedRows).toBe(rowsMatchingR);
    expect(second.matches).toEqual(findMatches(rows, "re"));

    const third = findMatchesIncremental(rows, "retry", second.cache);
    expect(third.scannedRows).toBe(new Set(second.matches.map((m) => m.rowIndex)).size);
    expect(third.matches).toEqual(findMatches(rows, "retry"));

    const fourth = findMatchesIncremental(rows, "retry loop", third.cache);
    expect(fourth.scannedRows).toBe(20);
    expect(fourth.matches).toEqual(findMatches(rows, "retry loop"));

    // Extending a zero-match query scans 0 rows.
    const miss = findMatchesIncremental(rows, "retry loop nope", fourth.cache);
    expect(miss.matches).toEqual([]);
    const missMore = findMatchesIncremental(rows, "retry loop nope again", miss.cache);
    expect(missMore.matches).toEqual([]);
    expect(missMore.scannedRows).toBe(0);

    // Prepending 30 older rows reuses the 400-row kept suffix and scans only the 30 prepended rows.
    const older = Array.from({ length: 30 }, (_, i) =>
      makeRow(`old-${i}`, i % 10 === 0 ? "retry loop old" : "older line"),
    );
    const combined = [...older, ...rows];
    noteKeptSuffix(combined, rows, rows.length, true);
    const afterPrepend = findMatchesIncremental(combined, "retry loop", fourth.cache);
    expect(afterPrepend.scannedRows).toBe(30);
    expect(afterPrepend.matches).toEqual(findMatches(combined, "retry loop"));
  });

  describe("useChatFind hook anchoring & paintFindHighlights DOM pass", () => {
    const scope = globalThis as Record<string, unknown>;
    const domKeys = [
      "window",
      "document",
      "navigator",
      "HTMLElement",
      "Element",
      "Node",
      "NodeFilter",
      "Event",
      "KeyboardEvent",
      "MouseEvent",
      "CSS",
      "Highlight",
      "IS_REACT_ACT_ENVIRONMENT",
    ] as const;
    const saved = domKeys.map((key) => [key, Object.getOwnPropertyDescriptor(scope, key)] as const);
    let dom: JSDOM;

    beforeAll(() => {
      dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
      const highlights = new Map<string, unknown>();
      class FakeHighlight {
        ranges: Range[];
        priority = 0;
        constructor(...ranges: Range[]) {
          this.ranges = ranges;
        }
      }
      Object.assign(scope, {
        window: dom.window,
        document: dom.window.document,
        navigator: dom.window.navigator,
        HTMLElement: dom.window.HTMLElement,
        Element: dom.window.Element,
        Node: dom.window.Node,
        NodeFilter: dom.window.NodeFilter,
        Event: dom.window.Event,
        KeyboardEvent: dom.window.KeyboardEvent,
        MouseEvent: dom.window.MouseEvent,
        CSS: { highlights },
        Highlight: FakeHighlight,
        IS_REACT_ACT_ENVIRONMENT: true,
      });
    });

    afterAll(async () => {
      clearFindHighlights();
      await settleReact();
      dom.window.close();
      for (const [key, descriptor] of saved) {
        if (descriptor) Object.defineProperty(scope, key, descriptor);
        else delete scope[key];
      }
    });

    test("anchors to most recent at bottom, nearest to viewport mid-chat, and preserves match across prepends", async () => {
      const initialRows = [
        makeRow("r-0", "alpha first"),
        makeRow("r-1", "alpha middle"),
        makeRow("r-2", "other text"),
        makeRow("r-3", "alpha recent"),
      ];
      let anchor: FindViewportAnchor | null = null;
      let latest: ChatFind | undefined;

      function Harness({ rows }: { rows: readonly AcpmuxRow[] }) {
        const find = useChatFind(rows, { readAnchor: () => anchor });
        latest = find;
        return null;
      }

      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      await act(async () => root.render(<Harness rows={initialRows} />));

      // 1. At bottom (anchor = null): starts at most recent match (r-3, index 2).
      await act(async () => latest?.show("alpha"));
      expect(latest?.active).toBe(2);
      expect(latest?.matches[latest!.active]?.rowId).toBe("r-3");

      // 2. Prepending older history preserves r-3 instead of jumping up to an older row.
      const prepended = [makeRow("old-0", "alpha ancient"), makeRow("old-1", "alpha older"), ...initialRows];
      noteKeptSuffix(prepended, initialRows, initialRows.length, true);
      await act(async () => root.render(<Harness rows={prepended} />));
      expect(latest?.matches.length).toBe(5);
      expect(latest?.active).toBe(4);
      expect(latest?.matches[latest!.active]?.rowId).toBe("r-3");

      // 3. Urgent keystroke keeps settledQuery & active stable until deferred commit settles.
      const previousAct = scope.IS_REACT_ACT_ENVIRONMENT;
      scope.IS_REACT_ACT_ENVIRONMENT = false;
      try {
        flushSync(() => latest?.setQuery("alpha old"));
        expect(latest?.query).toBe("alpha old");
        expect(latest?.settledQuery).toBe("alpha");
        expect(latest?.matches[latest!.active]?.rowId).toBe("r-3");
      } finally {
        scope.IS_REACT_ACT_ENVIRONMENT = previousAct;
      }
      await act(async () => {});
      expect(latest?.settledQuery).toBe("alpha old");
      expect(latest?.matches.length).toBe(1);
      expect(latest?.matches[latest!.active]?.rowId).toBe("old-1");

      // 4. Scrolled mid-chat (viewing r-0..r-1): opening a new search picks r-1, not top or bottom.
      anchor = { rowId: "r-0", visibleRowIds: ["r-0", "r-1"] };
      await act(async () => latest?.show("alpha"));
      expect(latest?.matches[latest!.active]?.rowId).toBe("r-1");

      act(() => root.unmount());
    });

    test("paintFindHighlights avoids per-text-node closest() walks while honoring skip, keep, join, and member rows", () => {
      const container = dom.window.document.createElement("div");
      const row = dom.window.document.createElement("div");
      row.dataset.rowId = "row-main";
      for (let i = 0; i < 80; i += 1) {
        const span = dom.window.document.createElement("span");
        span.textContent = `unrelated line ${i}`;
        row.appendChild(span);
      }
      const skip = dom.window.document.createElement("div");
      skip.dataset.findSkip = "";
      skip.textContent = "needle skipped";
      const keep = dom.window.document.createElement("span");
      keep.dataset.findKeep = "";
      keep.textContent = "needle kept";
      skip.appendChild(keep);
      row.appendChild(skip);

      const member = dom.window.document.createElement("div");
      member.dataset.findMember = "";
      member.dataset.rowId = "row-member";
      member.textContent = "needle in member";
      row.appendChild(member);

      const joined = dom.window.document.createElement("span");
      joined.dataset.findJoin = "";
      const a = dom.window.document.createElement("span");
      a.textContent = "nee";
      const b = dom.window.document.createElement("span");
      b.textContent = "dle";
      joined.append(a, b);
      row.appendChild(joined);
      container.appendChild(row);
      dom.window.document.body.appendChild(container);

      let closestCalls = 0;
      const origClosest = dom.window.Element.prototype.closest;
      dom.window.Element.prototype.closest = function (this: Element, selector: string) {
        if (container.contains(this)) closestCalls += 1;
        return origClosest.call(this, selector);
      } as typeof origClosest;

      try {
        const active = paintFindHighlights(container, "needle", { rowId: "row-main", card: false, occurrence: 1 });
        // Occurrence 0 in row-main is "needle kept", occurrence 1 is the joined "nee"+"dle".
        expect(active?.toString()).toBe("needle");
        expect(active?.startContainer === a.firstChild).toBe(true);
        expect(active?.endContainer === b.firstChild).toBe(true);
        // Should be bounded by O(rows + matched runs), never O(text nodes = 85+ * 3).
        expect(closestCalls).toBeLessThan(20);
      } finally {
        dom.window.Element.prototype.closest = origClosest;
        clearFindHighlights();
        container.remove();
      }
    });
  });
});
