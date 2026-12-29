// Regression coverage for Wave 5M runtime performance fixes:
// - Hot-path conditional spread cuts (useClaudeConnectFlow, chatMenu, surgeHold, useNeedsYou, popupDescriptors, revert, MessageRow, cloudV2Machines)
// - Hot-path ??= removals (chatSwitch, focusModality, editPrompt, prependAnchor, sessionIndex, streamReveal, frameBudget)
import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const scope = globalThis as Record<string, unknown>;
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    localStorage: dom.window.localStorage,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: dom.window.PointerEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(globals)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = value;
  }
  return { dom, saved };
}

describe("Wave 5M: hot-path conditional spread and ??= removals", () => {
  test("surgeHold, popupDescriptors, revert, and cloudV2Machines preserve exact optional-field shapes without spreads", async () => {
    const env = setupDom();
    try {
      const [surgeHold, popupDescriptors, revert, cloudV2Machines] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/conversation/surgeHold"),
          import("../src/ui/popupDescriptors"),
          import("../src/diff-viewer/revert"),
          import("../src/agent-session/acpmux/cloudV2Machines"),
        ]),
      );

      const sNoAt = surgeHold.surgeOfEvent("inbox", { surgeHeld: true, surge: { held: 3, needYou: 1 } }, 7);
      expect(sNoAt).toEqual({ held: 3, needYou: 1, seq: 7 });
      expect("at" in (sNoAt ?? {})).toBe(false);
      const threads = surgeHold.heldThreads({
        threads: [
          {
            threadId: "t1",
            label: "Worker",
            from: ["A"],
            sender: { session: "sess-a", label: "Worker" },
            count: 2,
            newestPreview: "Done",
            needYou: true,
            newestAt: 100,
            surgeHeld: true,
          },
        ],
      });
      expect(threads[0]?.fromSession).toBe("sess-a");
      expect(threads[0]?.sender).toEqual({ session: "sess-a", label: "Worker" });

      const trPlain = popupDescriptors.textRow("r1", "Title");
      expect("description" in trPlain).toBe(false);
      const trDesc = popupDescriptors.textRow("r2", "Title", "Sub");
      expect(trDesc.description).toBe("Sub");
      const pop = popupDescriptors.popoverDescription({ rows: [trPlain] });
      expect("title" in pop).toBe(false);
      const ctx = popupDescriptors.contextDescription([{ id: "a", label: "Open" }], { title: "Actions" });
      expect(ctx.title).toBe("Actions");

      const called: Array<{ op: string; params: Record<string, unknown> }> = [];
      const src = revert.diffRevertSource(
        {
          call: async (op: string, params?: Record<string, unknown>) => {
            called.push({ op, params: params ?? {} });
            return { undo: "tok-1" };
          },
        } as never,
        [revert.DIFF_REVERT_OPS.discard, revert.DIFF_REVERT_OPS.discardHunk, revert.DIFF_REVERT_OPS.undoDiscard],
      );
      expect(src?.revert).toBeDefined();
      expect("stageHunk" in (src ?? {})).toBe(false);
      await src!.revert!.discard(["a.ts"], "unstaged");
      expect("sources" in called[0]!.params).toBe(false);
      await src!.revert!.discard(["b.ts"], "unstaged", ["a.ts"]);
      expect(called[1]!.params.sources).toEqual(["a.ts"]);

      const folders = cloudV2Machines.cloudV2MachineFolders(
        (id) => `cloud-machine:${id}`,
        (path) => path,
        [{ id: "m1", name: "Box", stage: "running", folders: ["/home/cmux/repo"], last: "Build" }],
      );
      expect(folders).toEqual([
        { id: "/home/cmux/repo", label: "/home/cmux/repo", peer: "cloud-machine:m1", machine: "Box", note: "Build" },
      ]);
      expect("stage" in folders[0]!).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("sessionIndex, frameBudget, and streamReveal preserve exact semantics without ??=", async () => {
    const env = setupDom();
    try {
      const [sessionIndex, frameBudget, streamReveal] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/sessionIndex"),
          import("../src/agent-session/acpmux/conversation/frameBudget"),
          import("../src/agent-session/acpmux/streamReveal"),
        ]),
      );

      const sessions = [
        { sessionId: "s-1", title: "One" },
        { sessionId: "s-2", title: "Two" },
      ];
      expect(sessionIndex.findSession(sessions, "s-2")?.sessionId).toBe("s-2");
      expect(sessionIndex.findSession(sessions, "missing")).toBeUndefined();

      const budget = new frameBudget.FrameBudgetState();
      expect(budget.frame(16, 100)).toBe(false);
      expect(budget.frame(16, 116)).toBe(false);

      const text = "hello world from cmux stream reveal";
      const reveal = new streamReveal.StreamReveal();
      reveal.advance(text, 100, false);
      const shown = reveal.advance(text, 250, false);
      expect(shown).toBeGreaterThan(0);
      let drained = shown;
      for (let t = 266; t <= 1200 && drained < text.length; t += 16) {
        drained = reveal.advance(text, t, true);
      }
      expect(drained).toBe(text.length);
      const prependAnchor = await importWithDom(() => import("../src/agent-session/acpmux/list/prependAnchor"));
      const rows = [{ id: "b" }, { id: "a" }, { id: "c" }];
      const rowIndexOf = (list: readonly { readonly id: string }[], id: string) => {
        const idx = list.findIndex((r) => r.id === id);
        return idx >= 0 ? idx : undefined;
      };
      const postStartAt = (idx: number) => idx * 100;
      const displacedOnly = prependAnchor.resolvePreCommitCandidate(
        {
          sessionId: "s-1",
          preCommitScrollTop: 0,
          rowId: "a",
          preCommitStart: 10,
          candidates: [
            { rowId: "a", preCommitStart: 10, nextRowId: "b" },
            { rowId: "c", preCommitStart: 20, nextRowId: "a" },
          ],
        },
        rows,
        rowIndexOf,
        postStartAt,
      );
      expect(displacedOnly).toEqual({ rowId: "a", preCommitStart: 10, postCommitStart: 100 });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
