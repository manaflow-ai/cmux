import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import type { PageClient } from "../src/pages/shared/pageClient";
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

describe("perf wave 6U hot-path regressions", () => {
  test("RowMemo single-lookup get/read handles undefined values and generation promotion", async () => {
    const { RowMemo } = await import("../src/agent-session/shared/rowMemo");
    const memo = new RowMemo<object, number | undefined>(2);
    const k1 = {};
    const k2 = {};
    const k3 = {};

    let calls = 0;
    expect(
      memo.read(k1, () => {
        calls += 1;
        return undefined;
      }),
    ).toBeUndefined();
    // Second read hits young even though stored value is undefined
    expect(
      memo.read(k1, () => {
        calls += 1;
        return 99;
      }),
    ).toBeUndefined();
    expect(calls).toBe(1);

    // Writing k2 triggers retirement (limit=2): k1 & k2 move to #old
    memo.set(k2, 42);
    // Reading k1 from #old promotes it to #young without recomputing
    expect(
      memo.read(k1, () => {
        calls += 1;
        return 7;
      }),
    ).toBeUndefined();
    expect(calls).toBe(1);
    expect(memo.get(k2)).toBe(42);
    // k1 & k2 promotions hit limit=2 (retiring {k1, k2} to #old).
    // Adding k3 (#writes=1) and promoting k1 (#writes=2) retires {k3, k1} to #old, evicting untouched k2.
    memo.set(k3, 100);
    expect(memo.get(k1)).toBeUndefined();
    expect(memo.has(k1)).toBe(true);
    expect(memo.get(k3)).toBe(100);
    expect(memo.has(k2)).toBe(false);
  });

  test("revert hunkIndexAt binary search & bitmask diffRevertSource match exact semantics", async () => {
    const { DIFF_HUNK_STAGE_OPS, DIFF_REVERT_OPS, diffRevertSource, hunkIndexAt } =
      await import("../src/diff-viewer/revert");

    // Includes pure-deletion hunk (additionCount=0) adjacent to same-line addition hunk
    const hunks = [
      { additionStart: 2, additionCount: 3, deletionStart: 2, deletionCount: 1, hunkContent: [] },
      { additionStart: 10, additionCount: 0, deletionStart: 8, deletionCount: 4, hunkContent: [] },
      { additionStart: 10, additionCount: 2, deletionStart: 15, deletionCount: 0, hunkContent: [] },
      { additionStart: 30, additionCount: 5, deletionStart: 25, deletionCount: 3, hunkContent: [] },
    ];
    const diff = { hunks } as never;

    expect(hunkIndexAt({ hunks: [] } as never, "additions", 1)).toBeUndefined();
    expect(hunkIndexAt(diff, "additions", 1)).toBeUndefined();
    expect(hunkIndexAt(diff, "additions", 2)).toBe(0);
    expect(hunkIndexAt(diff, "additions", 4)).toBe(0);
    expect(hunkIndexAt(diff, "additions", 5)).toBeUndefined();
    expect(hunkIndexAt(diff, "additions", 10)).toBe(2);
    expect(hunkIndexAt(diff, "additions", 11)).toBe(2);
    expect(hunkIndexAt(diff, "additions", 12)).toBeUndefined();
    expect(hunkIndexAt(diff, "additions", 34)).toBe(3);
    expect(hunkIndexAt(diff, "additions", 35)).toBeUndefined();

    expect(hunkIndexAt(diff, "deletions", 8)).toBe(1);
    expect(hunkIndexAt(diff, "deletions", 11)).toBe(1);
    expect(hunkIndexAt(diff, "deletions", 15)).toBeUndefined();
    expect(hunkIndexAt(diff, "deletions", 27)).toBe(3);

    const fakePage = { call: async () => undefined } as unknown as PageClient;
    expect(diffRevertSource(null, [DIFF_REVERT_OPS.discard])).toBeUndefined();
    expect(diffRevertSource(fakePage, [])).toBeUndefined();
    expect(diffRevertSource(fakePage, [DIFF_REVERT_OPS.discard])).toBeUndefined();
    const stageOnly = diffRevertSource(fakePage, [DIFF_HUNK_STAGE_OPS.stage, DIFF_HUNK_STAGE_OPS.unstage]);
    expect(stageOnly?.revert).toBeUndefined();
    expect(stageOnly?.stageHunk).toBeDefined();
    const both = diffRevertSource(fakePage, [
      DIFF_REVERT_OPS.discard,
      DIFF_REVERT_OPS.discardHunk,
      DIFF_REVERT_OPS.undoDiscard,
      DIFF_HUNK_STAGE_OPS.stage,
      DIFF_HUNK_STAGE_OPS.unstage,
    ]);
    expect(both?.revert).toBeDefined();
    expect(both?.stageHunk).toBeDefined();
  });

  test("SummaryStore 0/1/2+ listeners & MarkdownFontZoom DOM/storage write dedup", async () => {
    const { SummaryStore, summaryText } = await import("../src/diff-viewer/hunkSummaries");
    const { MarkdownFontZoom, markdownDefaultFontSize } = await import("../src/pages/markdown/fontZoom");

    expect(summaryText({ text: "  Trimmed  " })).toBe("Trimmed");
    expect(summaryText({ text: "   " })).toBeNull();
    expect(summaryText(null)).toBeNull();

    const store = new SummaryStore(async (path) => (path === "ok.ts" ? "  Added guard  " : "   "));
    let hitsA = 0;
    let hitsB = 0;
    const stopA = store.subscribe("k1", () => {
      hitsA += 1;
    });
    const stopB = store.subscribe("k2", () => {
      hitsB += 1;
    });
    const stopB2 = store.subscribe("k2", () => {
      hitsB += 1;
    });
    store.want([
      {
        id: "1#0",
        itemId: "1",
        index: 0,
        path: "ok.ts",
        patch: "@@ -1 +1 @@\n+x",
        key: "k1",
        preview: "+x",
        additions: 1,
        deletions: 0,
      },
      {
        id: "2#0",
        itemId: "2",
        index: 0,
        path: "empty.ts",
        patch: "@@ -1 +1 @@\n+y",
        key: "k2",
        preview: "+y",
        additions: 1,
        deletions: 0,
      },
    ]);
    await new Promise<void>((resolve) => {
      const check = () => {
        if (store.get("k1").kind === "ready" && store.get("k2").kind === "failed") {
          off1();
          off2();
          resolve();
        }
      };
      const off1 = store.subscribe("k1", check);
      const off2 = store.subscribe("k2", check);
      check();
    });
    expect(store.get("k1")).toEqual({ kind: "ready", text: "Added guard" });
    expect(store.get("k2")).toEqual({ kind: "failed" });
    expect(hitsA).toBe(1);
    expect(hitsB).toBe(2);
    stopA();
    stopB();
    stopB2();
    store.close();

    // MarkdownFontZoom write dedup
    expect(markdownDefaultFontSize({ font: { size: "18.5px" } })).toBe(18.5);
    let cssWrites = 0;
    let setItemWrites = 0;
    let removeItemWrites = 0;
    const bag = new Map<string, string>();
    const zoom = new MarkdownFontZoom(
      {
        style: {
          setProperty: () => {
            cssWrites += 1;
          },
        },
      },
      {
        getItem: (k) => bag.get(k) ?? null,
        setItem: (k, v) => {
          setItemWrites += 1;
          bag.set(k, v);
        },
        removeItem: (k) => {
          removeItemWrites += 1;
          bag.delete(k);
        },
      },
    );
    zoom.setSettings({ font: { size: 16 } });
    expect(cssWrites).toBe(1);
    // Repeated identical settings writes 0 times
    zoom.setSettings({ font: { size: 16 } });
    expect(cssWrites).toBe(1);
    // Reset at default does 0 storage removeItem writes & 0 CSS writes
    zoom.run("zoomReset");
    expect(cssWrites).toBe(1);
    expect(removeItemWrites).toBe(0);
    // Clamp at max 40 skips redundant writes
    for (let i = 0; i < 30; i += 1) zoom.run("zoomIn");
    const writesAtMax = cssWrites;
    const setsAtMax = setItemWrites;
    zoom.run("zoomIn");
    expect(cssWrites).toBe(writesAtMax);
    expect(setItemWrites).toBe(setsAtMax);
  });

  test("LiveBook, OfferChildren, scrollAnchorHost, entranceClock, subagentDrafts, harnessSetup, diffWeight, theme, palette & solidAnnotationFills", async () => {
    const env = setupDom();
    try {
      const [
        liveMod,
        offerMod,
        scrollMod,
        entranceMod,
        draftsMod,
        harnessMod,
        diffWeightMod,
        themeMod,
        paletteMod,
        solidMod,
        shimmerMod,
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/pages/home-channels/live"),
          import("../src/agent-session/acpmux/offer/offerChildren"),
          import("../src/agent-session/acpmux/pane/scrollAnchorHost"),
          import("../src/agent-session/acpmux/conversation/entranceClock"),
          import("../src/agent-session/acpmux/subagents/subagentDrafts"),
          import("../src/agent-session/acpmux/harnessSetup"),
          import("../src/diffWeight"),
          import("../src/agent-session/shared/theme"),
          import("../src/pages/tasks/palette"),
          import("../src/diff-viewer/solidAnnotationFills"),
          import("../src/agent-session/acpmux/conversation/shimmerCadence"),
        ]),
      );

      // 1. LiveBook 0/1/2+ listeners & lazy done Set in rowsWritten
      const book = new liveMod.LiveBook();
      let liveA = 0;
      let liveB = 0;
      const stopLiveA = book.subscribe(() => {
        liveA += 1;
      });
      book.apply([
        {
          type: "step.delta",
          conversation: "c1",
          author: "chief",
          run: "r1",
          step: "talk:0",
          kind: "talk",
          seq: 0,
          text: "hi",
        },
      ]);
      expect(liveA).toBe(1);
      // rowsWritten when step is not ended yet is a no-op (lazy done Set not created)
      book.rowsWritten("c1", "chief", "r1", ["talk:0"]);
      expect(liveA).toBe(1);
      const stopLiveB = book.subscribe(() => {
        liveB += 1;
      });
      book.apply([
        {
          type: "step.delta",
          conversation: "c1",
          author: "chief",
          run: "r1",
          step: "talk:0",
          kind: "talk",
          seq: 1,
          text: "!",
          final: true,
        },
      ]);
      expect(liveA).toBe(2);
      expect(liveB).toBe(1);
      book.rowsWritten("c1", "chief", "r1", ["talk:0"]);
      expect(book.get("c1", "chief", "r1")?.steps).toEqual([]);
      stopLiveA();
      stopLiveB();

      // 2. OfferChildren attach reads events without object spread
      const changed: string[] = [];
      let resolveChanged!: () => void;
      const changedDone = new Promise<void>((resolve) => {
        resolveChanged = resolve;
      });
      const oc = new offerMod.OfferChildren(
        async (method) => {
          if (method === "_acpmux/attach") {
            return { events: [{ dir: "in", kind: "tool_call", msg: { update: { title: "Reading foo.ts" } } }] };
          }
          return undefined;
        },
        () => undefined,
        (child) => {
          changed.push(child);
          resolveChanged();
        },
      );
      oc.want([{ child: "child-1", status: "running" }]);
      await changedDone;
      expect(oc.activity("child-1")).toBe("Reading foo.ts");
      expect(changed).toEqual(["child-1"]);
      oc.reset(false);

      // 3. scrollAnchorHost withRecord + carriedPlace
      expect(scrollMod.carriedPlace({ scrollAnchor: { rowId: "r1", offset: 12, seq: 5 } })).toEqual({
        rowId: "r1",
        offset: 12,
        seq: 5,
      });
      expect(scrollMod.carriedPlace({ scrollAnchor: { rowId: "r1", offset: 12, seq: 0 } })).toEqual({
        rowId: "r1",
        offset: 12,
      });
      expect(
        scrollMod.withRecord({ rowId: "r2", offset: 4 }, { rowSeq: (id) => (id === "r1" ? 7 : undefined) }, [
          { id: "r1" },
          { id: "r2" },
        ]),
      ).toEqual({ rowId: "r2", offset: 4, seq: 7 });

      // 4. entranceClock sampleStalledEntrances single-WeakMap lookup (including null currentTime) & NOOP hold
      const fakeRow = { getAnimations: () => [] } as unknown as Element;
      const noop1 = entranceMod.holdEntranceForFirstFrame(fakeRow, {
        request: () => 1,
        cancel: () => {},
        post: () => () => {},
      });
      const noop2 = entranceMod.holdForFirstFrame([], {
        request: () => 1,
        cancel: () => {},
        post: () => () => {},
      });
      expect(noop1).toBe(noop2);

      let finishedAnim = false;
      const stalledAnim = {
        animationName: "cv-enter",
        playState: "running",
        currentTime: null,
        effect: {
          target: { closest: () => ({}) },
          getComputedTiming: () => ({ endTime: 180 }),
        },
        finish: () => {
          finishedAnim = true;
        },
      };
      const fakeDoc = { getAnimations: () => [stalledAnim] } as unknown as Document;
      expect(entranceMod.sampleStalledEntrances(fakeDoc)).toEqual({ watching: 1, finished: 0 });
      expect(entranceMod.sampleStalledEntrances(fakeDoc)).toEqual({ watching: 0, finished: 1 });
      expect(finishedAnim).toBe(true);

      // 5. subagentDrafts 0/1/2+ listeners, literal replacement with $&, wakeIntoSubagentDrafts timestamp check
      draftsMod.resetSubagentDraftsForTests();
      let draftA = 0;
      let draftB = 0;
      const unsubDraftA = draftsMod.subscribeSubagentDraft("c1\u0000sub1", () => {
        draftA += 1;
      });
      draftsMod.restoreSubagentDraft("c1\u0000sub1", { text: "v1", attachments: [] }, 1000);
      expect(draftA).toBe(1);
      const unsubDraftB = draftsMod.subscribeSubagentDraft("c1\u0000sub1", () => {
        draftB += 1;
      });
      draftsMod.restoreSubagentDraft("c1\u0000sub1", { text: "v2", attachments: [] }, 2000);
      expect(draftA).toBe(2);
      expect(draftB).toBe(1);
      draftsMod.wakeIntoSubagentDrafts({ "c1\u0000sub1": { text: "older", at: 1500 } }, 2500);
      expect(draftsMod.subagentDraft("c1\u0000sub1", 2500).text).toBe("v2");
      draftsMod.wakeIntoSubagentDrafts({ "c1\u0000sub1": { text: "newer", at: 3000 } }, 3000);
      expect(draftsMod.subagentDraft("c1\u0000sub1", 3000).text).toBe("newer");
      // Literal replacement handles $& safely without regex backreference expansion
      const token = "\uFFFCp1\uFFFC";
      const pastedMsg = draftsMod.draftMessage({
        text: `before ${token} and ${token}`,
        attachments: [{ id: "p1", kind: "pasted", name: "p1", text: "$&literal", size: 9 } as never],
      });
      expect(pastedMsg).toContain("$&literal");
      unsubDraftA();
      unsubDraftB();
      draftsMod.resetSubagentDraftsForTests();

      // 6. harnessSetup zero-alloc clearHarnessSetup
      harnessMod.resetHarnessSetupForTests();
      harnessMod.clearHarnessSetup("missing");
      expect(harnessMod.getHarnessSetup()).toBeUndefined();

      // 7. diffWeight precomputed TINT_ENTRIES
      const rootStyle = env.dom.window.document.documentElement.style;
      diffWeightMod.applyDiffTints(rootStyle as unknown as CSSStyleDeclaration, "muted");
      expect(rootStyle.getPropertyValue("--cmux-diff-line-tint")).toBe("7%");
      diffWeightMod.applyDiffTints(rootStyle as unknown as CSSStyleDeclaration, "theme");
      expect(rootStyle.getPropertyValue("--cmux-diff-line-tint")).toBe("");

      // 8. shared/theme cached agentOs & applyTerminalCodeFont
      themeMod.applyAgentDocumentMetadata();
      const os1 = env.dom.window.document.documentElement.dataset.agentOs;
      themeMod.applyAgentDocumentMetadata();
      expect(env.dom.window.document.documentElement.dataset.agentOs).toBe(os1);

      // 9. tasks/palette readablePalette & solidAnnotationFills & shimmerCadence clean teardown
      const pal = paletteMod.readablePalette({ "0": "#111111", "1": "#ff0000" }, "#1d1f21");
      expect(pal[0]).toBeDefined();
      expect(pal[1]).toBeDefined();
      const stopSolid = solidMod.followSolidAnnotationFills(env.dom.window.document as unknown as Document);
      stopSolid();
      const el = env.dom.window.document.createElement("span");
      env.dom.window.document.body.appendChild(el);
      const stopShimmer = shimmerMod.startShimmerCadence(el as unknown as HTMLElement);
      stopShimmer();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
