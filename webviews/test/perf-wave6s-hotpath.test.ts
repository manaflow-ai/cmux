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
  bind("navigator", dom.window.navigator);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("CustomEvent", dom.window.CustomEvent);
  bind("Event", dom.window.Event);
  bind("localStorage", dom.window.localStorage);
  bind("customElements", dom.window.customElements);
  saved.push([
    "__cmuxDiffLanguages",
    "__cmuxDiffLanguages" in globalThis,
    (globalThis as Record<string, unknown>).__cmuxDiffLanguages,
  ]);
  return { dom, saved };
}

describe("perf wave 6S hot-path regressions", () => {
  test("popupInset, visibleSlice, startRecoveryPreview, prefetch, forkHold, finishMoments, toolItems, and diff-languages registry keep exact semantics", async () => {
    const env = setupDom();
    try {
      const [
        popupInset,
        visibleSlice,
        startRecovery,
        prefetchMod,
        sentLine,
        toolItems,
        forkHold,
        finishMoments,
        diffReg,
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/ui/popupInset"),
          import("../src/ui/visibleSlice"),
          import("../src/agent-session/acpmux/startRecoveryPreview"),
          import("../src/protocol/intents/prefetch"),
          import("../src/agent-session/acpmux/conversation/sentMessageLineModel"),
          import("../src/agent-session/acpmux/direct/toolItems"),
          import("../src/agent-session/acpmux/forkHold"),
          import("../src/agent-session/acpmux/finish/finishMoments"),
          import("../src/diff-languages/registry"),
        ]),
      );

      // 1. diff-languages registry single-listener notification
      const reg = diffReg.createDiffLanguageRegistry({
        isBundled: () => false,
        extensionMap: {},
        register: () => {},
        isRegistered: () => false,
        resolveEmbedded: async () => [],
        warn: () => {},
      });
      let regHits = 0;
      const stopReg = reg.subscribe(() => {
        regHits += 1;
      });
      reg.install({ languages: [], overrides: [] });
      expect(regHits).toBe(1);
      stopReg();

      // 2. popupInset single- and multi-listener delivery
      let insetHits = 0;
      const stopI1 = popupInset.onPopupInsetChange(() => {
        insetHits += 1;
      });
      popupInset.setPopupInsetTop(36, "tabRow");
      expect(insetHits).toBe(1);
      const stopI2 = popupInset.onPopupInsetChange(() => {
        insetHits += 10;
      });
      popupInset.setPopupInsetTop(0, "tabRow");
      expect(insetHits).toBe(12);
      stopI1();
      stopI2();

      // 3. visibleSlice parse, single-listener store, and binary-search offsetRange
      expect(visibleSlice.parseVisibleSlice({ surface: "s1", revision: 2, top: 100, height: 300 }, "s1")).toEqual({
        revision: 2,
        top: 100,
        height: 300,
      });
      expect(visibleSlice.parseVisibleSlice({ surface: "s1", revision: 2, top: 100, height: -1 }, "s1")).toBeNull();
      const input = new visibleSlice.VisibleSliceInput();
      let sliceHits = 0;
      const stopSlice = input.subscribe(() => {
        sliceHits += 1;
      });
      input.setDrawn(1);
      input.show({ revision: 1, top: 20, height: 100 });
      expect(sliceHits).toBe(1);
      expect(input.get()?.top).toBe(20);
      stopSlice();
      const range = visibleSlice.offsetRange(
        10,
        (i) => i * 50,
        (i) => (i + 1) * 50,
        { low: 75, high: 225 },
      );
      expect(range).toEqual({ start: 1, end: 5 });

      // 4. startRecoveryPreview single-listener toggle
      startRecovery.setStartRecoveryPreview(true);
      startRecovery.setStartRecoveryPreview(false);

      // 5. PrefetchCache seeded value + promise reuse without ??=
      const cache = new prefetchMod.PrefetchCache<number>();
      cache.set("k1", 42);
      expect(cache.peek("k1")).toBe(42);
      const p1 = cache.prefetch("k1", async () => 99);
      const p2 = cache.prefetch("k1", async () => 99);
      expect(p1).toBe(p2);
      expect(await p1).toBe(42);

      // 6. sentMessageLineModel single-listener notification
      let lookHits = 0;
      const onLook = () => {
        lookHits += 1;
      };
      sentLine.listeners.add(onLook);
      sentLine.configureSentLook("arrow");
      expect(lookHits).toBe(1);
      sentLine.configureSentLook("sentence");
      expect(lookHits).toBe(2);
      sentLine.listeners.delete(onLook);

      // 7. toolItems nonEmptyInput + toolDiffs without locations
      const merged = toolItems.mergeToolItem(
        undefined,
        {
          kind: "edit",
          status: "completed",
          rawInput: {},
          args: { file_path: "/tmp/a.ts", old_string: "a", new_string: "b" },
        },
        "call-1",
        "",
        100,
      );
      expect(merged.tool?.diffs?.length).toBe(1);
      expect(merged.tool?.diffs?.[0]?.path).toBe("/tmp/a.ts");

      // 8. forkHold + finishMoments
      forkHold.holdFork({ sessionId: "s1", harness: "codex", model: "gpt-5" });
      expect(forkHold.heldFork("s1")?.model).toBe("gpt-5");
      forkHold.clearHeldFork("s1");
      expect(forkHold.heldFork("s1")).toBeUndefined();
      expect(finishMoments.startFinishMoment({ kind: "turn", session: "s1", turnStartedAt: 10 }, true)).toBe(true);
      finishMoments.endFinishMoment();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
