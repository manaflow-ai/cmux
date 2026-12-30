import { describe, expect, test } from "bun:test";
import type { RowBox } from "../src/pages/settings/menuDrag";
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
  bind("navigator", dom.window.navigator);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("CustomEvent", dom.window.CustomEvent);
  bind("Event", dom.window.Event);
  bind("MutationObserver", dom.window.MutationObserver);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("perf wave 6V hot-path regressions", () => {
  test("steadyRows caches keyOf, holds missing rows below highlight in order, and shares empty missing map", async () => {
    const { steadyRows } = await import("../src/agent-session/acpmux/newtab/steadyRows");
    type Row = { id: string; label: string };
    const keyOf = (r: Row) => r.id;

    const s1 = steadyRows(
      undefined,
      [
        { id: "a", label: "A" },
        { id: "b", label: "B" },
        { id: "c", label: "C" },
      ],
      "q",
      1000,
      keyOf,
    );
    expect(s1.missing.size).toBe(0);

    // Same query & identical rows keeps exact previous SteadyState reference
    const s1Same = steadyRows(
      s1,
      [
        { id: "a", label: "A" },
        { id: "b", label: "B" },
        { id: "c", label: "C" },
      ],
      "q",
      1100,
      keyOf,
      "a",
    );
    expect(s1Same).toBe(s1);

    // "b" disappears temporarily while highlighted row is "a": "b" stays held in order before "c"
    const s2 = steadyRows(
      s1,
      [
        { id: "a", label: "A" },
        { id: "c", label: "C" },
        { id: "d", label: "D" },
      ],
      "q",
      1200,
      keyOf,
      "a",
    );
    expect(s2.rows.map((r) => r.id)).toEqual(["a", "b", "c", "d"]);
    expect(s2.missing.get("b")).toBe(1200);

    // After ROW_HOLD_MS (1000ms), "b" expires and missing returns to empty
    const s3 = steadyRows(
      s2,
      [
        { id: "a", label: "A" },
        { id: "c", label: "C" },
        { id: "d", label: "D" },
      ],
      "q",
      2200,
      keyOf,
      "a",
    );
    expect(s3.rows.map((r) => r.id)).toEqual(["a", "c", "d"]);
    expect(s3.missing.size).toBe(0);
  });

  test("menuDrag binary-search dropTarget, block, and shifts keep exact semantics", async () => {
    const { block, dropTarget, shifts } = await import("../src/pages/settings/menuDrag");
    const rows: RowBox[] = [
      { flat: 0, path: [0], depth: 0, top: 0, bottom: 20, folder: false, open: false, children: 0 },
      { flat: 1, path: [1], depth: 0, top: 20, bottom: 40, folder: true, open: true, children: 1 },
      { flat: 2, path: [1, 0], depth: 1, top: 40, bottom: 60, folder: false, open: false, children: 0 },
      { flat: 3, path: [2], depth: 0, top: 60, bottom: 80, folder: false, open: false, children: 0 },
    ];
    expect(block(rows, [1])).toEqual({ first: 1, last: 2 });
    expect(block(rows, [99])).toEqual({ first: -1, last: -1 });
    // Drag row [0] down past row [2] (y = 75, after midpoint 50 of shifted row [2])
    const target = dropTarget(rows, [0], 20, 75, 0);
    expect(target).not.toBeNull();
    expect(target?.slot).toBe(3);
    // Drag row [3] to very top (y = 1)
    const topTarget = dropTarget(rows, [2], 20, 1, 0);
    expect(topTarget?.slot).toBe(0);
    expect(shifts(rows, 0, 0, 20, 2).get(1)).toBe(-20);
  });

  test("retryModelSections, viewer-hunks, item-navigation, subagentTranscriptModel, railRows, and recentWallpapers", async () => {
    const [retryMod, hunksMod, navMod, subTxMod, railMod, wallMod] = await Promise.all([
      import("../src/agent-session/acpmux/conversation/retryModelSections"),
      import("../src/viewer-hunks"),
      import("../src/diff-viewer/item-navigation"),
      import("../src/agent-session/acpmux/backgroundTasks/subagentTranscriptModel"),
      import("../src/agent-session/acpmux/threadMinimap/railRows"),
      import("../src/pages/settings/recentWallpapers"),
    ]);

    // 1. retryModelSections deduplication with current replacing earlier alias
    const unique = retryMod.uniqueRetryModels(
      [
        { id: "opus", name: "Claude Opus 5.5", release: "opus-5.5" },
        { id: "opus-5.5", name: "Opus 5.5", release: "opus-5.5" },
        { id: "sonnet", name: "Sonnet 5.5" },
      ],
      "opus-5.5",
    );
    expect(unique.map((m) => m.id)).toEqual(["opus-5.5", "sonnet"]);

    // 2. viewer-hunks buildHunkAnchors + nextHunkIndex
    const anchors = hunksMod.buildHunkAnchors([
      {
        id: "collapsed",
        collapsed: true,
        fileDiff: { hunks: [{ additionStart: 1, additionCount: 2, deletionStart: 1, deletionCount: 0 }] } as never,
      },
      { id: "empty", fileDiff: null },
      {
        id: "f1",
        fileDiff: { hunks: [{ additionStart: 5, additionCount: 2, deletionStart: 5, deletionCount: 0 }] } as never,
      },
      {
        id: "f3",
        fileDiff: { hunks: [{ additionStart: 1, additionCount: 0, deletionStart: 3, deletionCount: 1 }] } as never,
      },
    ]);
    expect(anchors).toEqual([
      { itemId: "f1", lineNumber: 5, side: "additions" },
      { itemId: "f3", lineNumber: 3, side: "deletions" },
    ]);
    expect(hunksMod.nextHunkIndex(anchors, -1, "f2", 1, ["f1", "f2", "f3"])).toBe(1);
    expect(hunksMod.nextHunkIndex(anchors, -1, "f2", -1, ["f1", "f2", "f3"])).toBe(0);

    // 3. diff-viewer/item-navigation
    const diffItems = [{ id: "a" }, { id: "b" }, { id: "c" }] as never[];
    expect(navMod.scrollTargetForItem("b", diffItems)).toBe("b");
    expect(navMod.scrollTargetForItem("missing", diffItems)).toBe("a");
    expect(navMod.adjacentItemId("b", diffItems, 1)).toBe("c");
    expect(navMod.adjacentItemId("b", diffItems, -1)).toBe("a");
    expect(navMod.adjacentItemId("missing", diffItems, -1)).toBe("c");
    expect(navMod.visibleItemId(diffItems, 150, (id) => ({ a: 0, b: 100, c: 250 })[id])).toBe("b");

    // 4. subagentTranscriptModel early-return carryRange & windowRange
    expect(subTxMod.carryRange([], [], { start: 0 })).toEqual({ start: 0 });
    expect(subTxMod.windowRange([{ id: "r1" }, { id: "r2" }], "r1")).toEqual({ start: 0 });

    // 5. railRows zero-alloc pending & indexed prefix checks + findHeld
    const rr = railMod.turnRows([{ index: 0, id: "u1", key: "s1#user-1", prompt: "hi", reply: [] }], 2, "s1");
    expect(rr.keyIndex("s1#pending:0")).toBe(0);
    expect(rr.keyIndex("s1#pending:1")).toBe(1);
    expect(rr.keyIndex("s1#pending:2")).toBeUndefined();
    expect(rr.keyIndex("s1#pending:01")).toBeUndefined();
    expect(rr.keyIndex("s1#user-1")).toBe(2);
    expect(rr.findHeld((item) => item.id === "u1")).toBe(2);
    expect(rr.findHeld((item) => item.id === "nope")).toBe(-1);

    // 6. recentWallpapers hoisted ALWAYS_TRUE & shelfMiddle
    expect(wallMod.shelfMiddle(["w1", "w2"], ["p1", "p2"])).toEqual(["w1", "w2", "p1"]);
    expect(wallMod.rememberPick(["w1"], ["p1", "p2"], "w2")).toEqual(["w2", "w1"]);
    const unchanged = ["w1", "w2", "w3"];
    expect(wallMod.rememberPick(unchanged, ["p1"], "w2")).toBe(unchanged);
  });

  test("harnessHealthNoticeModel 0/1/2+ skip listeners, stickyScrollClip NOOP, uiPointer overlay, and newChatEntrance parts", async () => {
    const env = setupDom();
    try {
      const [healthMod, stickyMod, overlayMod, entranceMod] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/harnessHealthNoticeModel"),
          import("../src/pages/editor/stickyScrollClip"),
          import("../src/agent-session/acpmux/uiPointer/overlay"),
          import("../src/agent-session/acpmux/newChatEntrance"),
        ]),
      );

      // 1. harnessHealthNoticeModel 0/1/2+ skipListeners fast path
      healthMod.skip("codex", "1.0.0");
      let hitsA = 0;
      let hitsB = 0;
      const stopA = healthMod.subscribeSkipped(() => {
        hitsA += 1;
      });
      healthMod.skip("claude", "2.0.0");
      expect(hitsA).toBe(1);
      const stopB = healthMod.subscribeSkipped(() => {
        hitsB += 1;
      });
      healthMod.skip("gemini", "3.0.0");
      expect(hitsA).toBe(2);
      expect(hitsB).toBe(1);
      stopA();
      stopB();

      // 2. stickyScrollClip returns shared NOOP for null host
      expect(stickyMod.installStickyScrollClip(null)).toBe(stickyMod.installStickyScrollClip(null));

      // 3. uiPointer overlay show/hide/remove without spread error
      const ov = overlayMod.createOverlay(env.dom.window.document as unknown as Document, {
        density: "compact",
        placement: "above",
      });
      const target = env.dom.window.document.createElement("button");
      env.dom.window.document.body.appendChild(target);
      ov.show(target as unknown as Element, { x: 10, y: 10 });
      ov.hide();
      ov.remove();

      // 4. newChatEntrance hoisted Keyframes across rise/bloom/focus
      const main = env.dom.window.document.createElement("div");
      main.className = "acpmux-main";
      const hero = env.dom.window.document.createElement("div");
      const title = env.dom.window.document.createElement("h1");
      title.className = "acpmux-empty-title-anchor";
      hero.appendChild(title);
      main.appendChild(hero);
      env.dom.window.document.body.appendChild(main);
      const rise1 = entranceMod.newChatEntranceParts(hero as unknown as Element, "rise");
      const rise2 = entranceMod.newChatEntranceParts(hero as unknown as Element, "rise");
      expect(rise1.length).toBe(1);
      expect(rise1[0]!.from).toBe(rise2[0]!.from);
      expect(entranceMod.newChatEntranceParts(hero as unknown as Element, "bloom").length).toBe(1);
      expect(entranceMod.newChatEntranceParts(hero as unknown as Element, "focus").length).toBe(1);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
