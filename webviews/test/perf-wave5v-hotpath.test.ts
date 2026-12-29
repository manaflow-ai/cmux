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

describe("runtime perf wave 5V hot-path loop & allocation parity", () => {
  test("readPastTurns, workflowDraft, digestMembers, and AttachmentUndo preserve exact behavior", async () => {
    const env = setupDom();
    try {
      const [{ readPastTurns }, { workflowDraft }, { digestMembers }, { inboxThreadKey }, { AttachmentUndo }] =
        await Promise.all([
          importWithDom(() => import("../src/agent-session/acpmux/pastChatModel")),
          importWithDom(() => import("../src/agent-session/acpmux/summary/foldWorkflows")),
          importWithDom(() => import("../src/agent-session/acpmux/conversation/digestMembers")),
          importWithDom(() => import("../src/agent-session/acpmux/conversation/inboxNotice")),
          importWithDom(() => import("../src/pages/home-channels/attachmentUndo")),
        ]);

      expect(readPastTurns([{ prompt: "hi", answer: "yo" }, { prompt: "only" }, { answer: "bad" }, null])).toEqual([
        { prompt: "hi", answer: "yo" },
        { prompt: "only", answer: "" },
      ]);
      expect(readPastTurns([null])).toBeUndefined();

      expect(workflowDraft({ scriptPath: "/tmp/wf.py" })).toBe('Workflow({"scriptPath":"/tmp/wf.py"})');
      expect(workflowDraft({ scriptPath: "/tmp/wf.py", args: { a: 1 } }, "run-7")).toBe(
        'Workflow({"scriptPath":"/tmp/wf.py","resumeFromRunId":"run-7","args":{"a":1}})',
      );

      const members = digestMembers([
        { id: "r1", kind: "assistant" } as never,
        { id: "r2", kind: "assistant", laneNoticeBatch: true } as never,
        { id: "r3", kind: "assistant", inboxThread: { threadId: "t1" } } as never,
        {
          id: "r4",
          kind: "assistant",
          incoming: { kind: "inbox", notice: { threads: [{ threadId: "t2" }, { threadId: "t3" }] } },
        } as never,
      ]);
      expect(members).toEqual([
        "r1",
        inboxThreadKey("r3", "t1"),
        "r4",
        inboxThreadKey("r4", "t2"),
        inboxThreadKey("r4", "t3"),
      ]);

      const undo = new AttachmentUndo<string>();
      undo.record({ kind: "add", items: ["a", "b"], index: 0, depth: 1 });
      undo.record({ kind: "add", items: ["b"], index: 1, depth: 2 });
      undo.forget((item) => item === "b");
      expect(undo.takeUndo(1)).toEqual({ kind: "add", items: ["a"], index: 0, depth: 1 });
      expect(undo.takeUndo(0)).toBeUndefined();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("recordedConversationEvents flattens multi-page exports in ascending order", async () => {
    const env = setupDom();
    try {
      const { recordedConversationEvents } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/exportEvents"),
      );

      const events = await recordedConversationEvents(
        "s1",
        {
          detail: async () => ({ lastSeq: 4 }),
          page: async ({ beforeSeq }) =>
            beforeSeq === 5
              ? {
                  events: [
                    { seq: 3, sessionId: "s1", msg: {} } as never,
                    { seq: 4, sessionId: "s1", msg: {} } as never,
                  ],
                  hasMore: true,
                }
              : {
                  events: [
                    { seq: 1, sessionId: "s1", msg: {} } as never,
                    { seq: 2, sessionId: "s1", msg: {} } as never,
                  ],
                  hasMore: false,
                },
        },
        () => true,
      );
      expect(events.map((e) => e.seq)).toEqual([1, 2, 3, 4]);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
