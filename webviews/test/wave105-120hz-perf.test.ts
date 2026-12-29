import { describe, expect, test } from "bun:test";
import { sameShallowList } from "../src/agent-session/acpmux/pane/rowsStore";
import { reconcileNativeWorkflowPhases } from "../src/agent-session/acpmux/session-info/native/tasks";
import { toolResult } from "../src/agent-session/acpmux/conversation/toolResult";
import { mcpLabel, mcpPlainName, mcpTarget, type McpCall } from "../src/agent-session/acpmux/conversation/mcpCalls";
import { summarizeDrag } from "../src/agent-session/acpmux/composer/dropOverlayState";
import { clearPushedDrops, noteDomDrop } from "../src/agent-session/acpmux/composer/dropPush";
import type { WorkflowSummary } from "../src/agent-session/acpmux/summary/workflow";

describe("wave105 120Hz perf optimizations", () => {
  describe("rowsStore sameShallowList", () => {
    test("compares object lists without Object.keys allocations and checks Object.hasOwn", () => {
      expect(sameShallowList([{ a: 1, b: "x" }], [{ b: "x", a: 1 }])).toBe(true);
      expect(sameShallowList([{ a: 1, b: undefined }], [{ a: 1, c: undefined }])).toBe(false);
      expect(sameShallowList([{ a: 1 }], [{ a: 1, b: 2 }])).toBe(false);
      expect(sameShallowList([{ a: Number.NaN }], [{ a: Number.NaN }])).toBe(true);
      expect(sameShallowList([{ a: 1 }], [{ a: 2 }])).toBe(false);
    });
  });

  describe("tasks reconcileNativeWorkflowPhases", () => {
    const workflow = (state: WorkflowSummary["state"], agentState: "running" | "pending" | "done"): WorkflowSummary =>
      ({
        id: "wf-1",
        state,
        phases: [{ id: "p-1", title: "Phase 1", agentIds: ["a-1"] }],
        agents: [{ id: "a-1", state: agentState }],
      }) as unknown as WorkflowSummary;

    test("preserves previous identity when unchanged and detects removed phases", () => {
      const wf = [workflow("running", "running")];
      const first = reconcileNativeWorkflowPhases(wf, {});
      expect(first["wf-1/p-1"]).toEqual({ started: true, open: true });

      const same = reconcileNativeWorkflowPhases(wf, first);
      expect(same).toBe(first);

      // Removing a workflow must return a new empty map (key count differs).
      const empty = reconcileNativeWorkflowPhases([], first);
      expect(empty).not.toBe(first);
      expect(empty).toEqual({});
    });
  });

  describe("toolResult repeated structuredContent with sameJson", () => {
    test("deduplicates matching JSON text regardless of key order while keeping precision-sensitive numbers", () => {
      const structured = { a: 1, b: "two" };
      const reorderedText = JSON.stringify({ b: "two", a: 1 });
      const res = toolResult(
        JSON.stringify({
          content: [{ type: "text", text: reorderedText }],
          structuredContent: structured,
        }),
      );
      expect(res.lang).toBe("json");
      expect(res.text).toBe(JSON.stringify(structured, null, 2));

      const distinct = toolResult(
        JSON.stringify({
          content: [{ type: "text", text: JSON.stringify({ a: 2, b: "two" }) }],
          structuredContent: structured,
        }),
      );
      expect(distinct.lang).toBe("text");
    });
  });

  describe("mcpCalls zero-alloc helpers", () => {
    const call = (args: Record<string, unknown>, tool = "start_session", server = "cmux_subsessions"): McpCall => ({
      server,
      tool,
      args,
    });

    test("mcpTarget resolves direct names and ID keys via Object.hasOwn", () => {
      const names = new Map([["id-42", "Sidebar Fix"]]);
      expect(mcpTarget(call({ name: "my-chat" }), names)).toBe("my-chat");
      expect(mcpTarget(call({ session_id: "id-42" }), names)).toBe("Sidebar Fix");
      expect(mcpTarget(call({ session_id: "missing" }), names)).toBeUndefined();
      expect(mcpPlainName(call({ name: "demo" }))).toContain("cmux subsessions");
    });

    test("mcpLabel finds shared target across multiple calls in one pass", () => {
      const t = ((key: string, params?: Record<string, unknown>) =>
        `${key}:${JSON.stringify(params ?? {})}`) as unknown as Parameters<typeof mcpLabel>[0];
      const names = new Map<string, string>();
      const sameTarget = mcpLabel(t, [call({ name: "alpha" }), call({ name: "alpha" })], names);
      const diffTarget = mcpLabel(t, [call({ name: "alpha" }), call({ name: "beta" })], names);
      expect(sameTarget).toContain("alpha");
      expect(diffTarget).not.toContain("alpha");
    });
  });

  describe("dropOverlayState summarizeDrag (120Hz dragover)", () => {
    test("classifies photos, pdfs, mixed files, and unknown MIME types in a single pass", () => {
      const makeTransfer = (items: { kind: string; type: string }[]) => ({
        types: ["Files"],
        items,
      });

      expect(
        summarizeDrag(
          makeTransfer([
            { kind: "file", type: "image/PNG" },
            { kind: "string", type: "text/plain" },
            { kind: "file", type: "image/jpeg" },
          ]),
          true,
        ),
      ).toEqual({ count: 2, kind: "photos", refused: false });

      expect(summarizeDrag(makeTransfer([{ kind: "file", type: "image/png" }]), false)).toEqual({
        count: 1,
        kind: "photos",
        refused: true,
      });

      expect(summarizeDrag(makeTransfer([{ kind: "file", type: "application/PDF" }]), false)).toEqual({
        count: 1,
        kind: "pdfs",
        refused: false,
      });

      expect(
        summarizeDrag(
          makeTransfer([
            { kind: "file", type: "image/png" },
            { kind: "file", type: "application/pdf" },
          ]),
          true,
        ),
      ).toEqual({ count: 2, kind: "files", refused: false });

      expect(summarizeDrag(makeTransfer([{ kind: "file", type: "" }]), true)).toEqual({
        count: 1,
        kind: "files",
        refused: false,
      });
    });
  });

  describe("dropPush noteDomDrop", () => {
    test("accepts ArrayLike<File> directly without Array.from", () => {
      clearPushedDrops();
      const fakeFileList: ArrayLike<File> = {
        length: 2,
        0: { name: "a.png" } as File,
        1: { name: "b.pdf" } as File,
      };
      expect(() => noteDomDrop(fakeFileList)).not.toThrow();
      clearPushedDrops();
    });
  });
});
