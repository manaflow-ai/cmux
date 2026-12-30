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
  bind("Node", dom.window.Node);
  bind("Event", dom.window.Event);
  bind("CustomEvent", dom.window.CustomEvent);
  return { dom, saved };
}

describe("runtime perf wave 5U hot-path parity & key omission", () => {
  test("leftoverShown, approvedPlanOf, chatPlace, and cloudChatUnavailable preserve optional key omission", async () => {
    const env = setupDom();
    try {
      const [{ leftoverShown }, { approvedPlanOf }, { chatPlace }, { cloudChatUnavailable }, { quickChatName }] =
        await Promise.all([
          importWithDom(() => import("../src/agent-session/acpmux/autoSession/leftover")),
          importWithDom(() => import("../src/agent-session/acpmux/approvedPlan")),
          importWithDom(() => import("../src/agent-session/acpmux/chatMachine")),
          importWithDom(() => import("../src/agent-session/acpmux/cloudChatRecovery")),
          importWithDom(() => import("../src/agent-session/acpmux/pane/quickHost")),
        ]);

      const noPatch = leftoverShown({ files: ["a.ts", { path: "b.ts" }, { path: "" }, null] });
      expect(noPatch).toEqual({ files: ["a.ts", "b.ts"] });
      expect("patch" in noPatch).toBe(false);

      const withPatch = leftoverShown({ files: ["a.ts"], patch: "diff" });
      expect(withPatch).toEqual({ files: ["a.ts"], patch: "diff" });

      const barePlan = approvedPlanOf({ markdown: "Step 1", permissionId: "p1", edited: true });
      expect(barePlan).toEqual({ markdown: "Step 1", permissionId: "p1", edited: true });
      expect("turn" in barePlan!).toBe(false);
      expect("at" in barePlan!).toBe(false);

      const fullPlan = approvedPlanOf({ markdown: "Step 1", permissionId: "p1", turn: 2, at: 99 });
      expect(fullPlan?.turn).toBe(2);
      expect(fullPlan?.at).toBe(99);

      const emptyPlace = chatPlace({});
      expect("origin" in emptyPlace).toBe(false);
      expect("ownerCloud" in emptyPlace).toBe(false);

      const deletedNoMachine = cloudChatUnavailable({ reason: "offline" }, "deleted");
      expect(deletedNoMachine).toEqual({ reason: "machineDeleted" });
      expect("machine" in deletedNoMachine).toBe(false);

      const pausedNamed = cloudChatUnavailable({ reason: "offline" }, "paused", "vm-1");
      expect(pausedNamed).toEqual({ reason: "paused", machine: "vm-1" });

      expect(quickChatName("\n  \n  hello world  \nsecond line")).toBe("hello world");
      expect(quickChatName("   \n\t  ")).toBeUndefined();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("perfPanelModel, defaultMachineSizeOptions, and customizeBarModel preserve single-pass parity", async () => {
    const env = setupDom();
    try {
      const [{ notesOf, spansOf, waterfall }, { defaultMachineSizeOptions }, { barState }] = await Promise.all([
        importWithDom(() => import("../src/agent-session/acpmux/perfPanelModel")),
        importWithDom(() => import("../src/pages/settings/editors/defaultMachineSize")),
        importWithDom(() => import("../src/agent-session/acpmux/customizeBar/customizeBarModel")),
      ]);

      const events = [
        { kind: "note" as const, seq: 1, at: 1, text: "n1" },
        { kind: "span" as const, seq: 2, at: 2, name: "s1", ms: 10 },
        { kind: "note" as const, seq: 3, at: 3, text: "n2" },
        { kind: "span" as const, seq: 4, at: 4, name: "s2", ms: 20 },
      ];
      expect(notesOf(events).map((n) => n.text)).toEqual(["n2", "n1"]);
      expect(spansOf(events).map((s) => s.name)).toEqual(["s2", "s1"]);

      const wf = waterfall({
        ms: 10,
        budgetMs: 15,
        parts: [
          { name: "a", startMs: 0, ms: 5 },
          { name: "b", startMs: 5, ms: 15 },
        ],
      });
      expect(wf.bars.length).toBe(2);
      expect(wf.bars[1]?.width).toBe(75);
      expect(wf.budgetAt).toBe(75);

      const unlocked = defaultMachineSizeOptions("md", { plan_id: "next_plus", max_cpu: 4 });
      expect(unlocked.selected).toBe("md");
      expect("selectedLockedPlan" in unlocked).toBe(false);
      expect("requiresPlan" in unlocked.options[0]!).toBe(false);

      const locked = defaultMachineSizeOptions("xl", { plan_id: "next_plus", max_cpu: 4 });
      expect(locked.selectedLockedPlan).toBe("Max");

      const preview = barState({
        changes: [{ part: "themes" }],
        problems: [{ path: "a.json", message: "bad" }],
      });
      expect(preview.kind).toBe("preview");
      expect("generation" in preview).toBe(false);
      if (preview.kind === "preview") {
        expect("line" in preview.problems[0]!).toBe(false);
      }
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
