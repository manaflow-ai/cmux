import { describe, expect, test } from "bun:test";
import {
  annotationDraft,
  applyViewerAnnotation,
  clearAnnotations,
  flushAnnotationDrafts,
  setAnnotationComposer,
  type ResponseAnnotation,
} from "../src/agent-session/acpmux/annotations/annotationModel";
import type { BackgroundGroup } from "../src/agent-session/acpmux/backgroundTasks/backgroundTasks";
import { panelSections } from "../src/agent-session/acpmux/backgroundTasks/backgroundTasksPanelModel";
import { lastWalkthrough, toolWalkthrough } from "../src/agent-session/acpmux/conversation/walkthroughModel";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

function spyJsonParse() {
  const real = JSON.parse;
  let calls = 0;
  JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
    calls += 1;
    return real(...args);
  }) as typeof JSON.parse;
  return {
    get calls() {
      return calls;
    },
    reset() {
      calls = 0;
    },
    restore() {
      JSON.parse = real;
    },
  };
}

describe("Wave 58 — Walkthrough WeakMap memoization, batched annotation removals, and single-pass backgroundTasks", () => {
  test("walkthroughModel: toolWalkthrough and lastWalkthrough WeakMap-memoize completed tool outputs", () => {
    const payload = JSON.stringify({
      output:
        'cmux.walkthrough {"walkthrough":1,"url":"http://localhost:3000","passed":true,"steps":[{"n":1,"line":"open page","ok":true,"skipped":false}]}',
    });
    const tool = {
      id: "t-1",
      title: "verify",
      status: "completed" as const,
      output: payload,
    };
    const rows = [
      { id: "r-1", kind: "activity" as const, at: 1000, items: [{ id: "i-1", kind: "tool" as const, tool }] },
    ] as unknown as AcpmuxRow[];

    const first = toolWalkthrough(tool);
    expect(first?.url).toBe("http://localhost:3000");
    expect(first?.passed).toBe(true);

    const parse = spyJsonParse();
    try {
      for (let i = 0; i < 50; i += 1) {
        expect(toolWalkthrough(tool)).toBe(first);
        expect(lastWalkthrough(rows)).toBe(first);
      }
      expect(parse.calls).toBe(0);
    } finally {
      parse.restore();
    }
  });

  test("annotationModel: applyViewerAnnotation batches sent removals into 1 write and skips unchanged localStorage writes", () => {
    const scope = globalThis as { localStorage?: Storage };
    const prev = scope.localStorage;
    const map = new Map<string, string>();
    let setCalls = 0;
    scope.localStorage = {
      get length() {
        return map.size;
      },
      key: (i: number) => [...map.keys()][i] ?? null,
      getItem: (k: string) => (map.has(k) ? map.get(k)! : null),
      setItem: (k: string, v: string) => {
        setCalls += 1;
        map.set(k, v);
      },
      removeItem: (k: string) => void map.delete(k),
      clear: () => map.clear(),
    };
    const session = "wave58-ann-session";
    let confirmSend: (() => void) | undefined;
    const unregister = setAnnotationComposer(session, {
      send: (_sent, done) => {
        confirmSend = done;
        return true;
      },
      focusPrompt: () => {},
    });
    try {
      const makeAnn = (id: string): ResponseAnnotation => ({
        id,
        text: `note ${id}`,
        source: { messageId: "m1", startOffset: 0, endOffset: 5 },
        where: { kind: "file", path: "README.md", startLine: 1, endLine: 1 },
      });
      applyViewerAnnotation(session, { op: "put", annotation: makeAnn("a0") });
      applyViewerAnnotation(session, { op: "put", annotation: makeAnn("a1") });
      applyViewerAnnotation(session, { op: "put", annotation: makeAnn("a2") });
      applyViewerAnnotation(session, { op: "put", annotation: makeAnn("a3") });
      flushAnnotationDrafts();
      const afterPutSets = setCalls;
      // Flushing again with no changes performs 0 localStorage writes.
      flushAnnotationDrafts();
      expect(setCalls).toBe(afterPutSets);

      applyViewerAnnotation(session, { op: "send", annotation: makeAnn("a4"), with: ["a1", "a2", "a3"] });
      expect(annotationDraft(session).annotations.length).toBe(5);
      confirmSend?.();
      expect(annotationDraft(session).annotations.map((a) => a.id)).toEqual(["a0"]);
      flushAnnotationDrafts();
      expect(setCalls).toBe(afterPutSets + 1);
    } finally {
      clearAnnotations(session);
      flushAnnotationDrafts();
      unregister();
      if (prev === undefined) delete scope.localStorage;
      else scope.localStorage = prev;
    }
  });

  test("backgroundTasksPanelModel: single-pass panelSections splits live/finished groups and chat commands identically", () => {
    const groups: BackgroundGroup[] = [
      {
        id: "agent:a1",
        kind: "agent",
        name: "Running Agent",
        state: "running",
        running: [],
        finished: [],
        total: 0,
        failed: 0,
      },
      {
        id: "agent:a2",
        kind: "agent",
        name: "Done Agent",
        state: "done",
        running: [],
        finished: [],
        total: 0,
        failed: 0,
      },
      {
        id: "commands:chat",
        kind: "commands",
        name: "This chat",
        state: "running",
        running: [{ id: "c1", kind: "command", title: "dev", state: "running" }],
        finished: [{ id: "c2", kind: "command", title: "build", state: "done" }],
        total: 2,
        failed: 0,
      },
    ];
    const sections = panelSections(groups);
    expect(sections.map((s) => s.id)).toEqual(["running", "finished"]);
    expect(sections[0]!.groups.map((g) => g.id)).toEqual(["agent:a1"]);
    expect(sections[0]!.commands.map((c) => c.id)).toEqual(["c1"]);
    expect(sections[1]!.groups.map((g) => g.id)).toEqual(["agent:a2"]);
    expect(sections[1]!.commands.map((c) => c.id)).toEqual(["c2"]);

    // Omitted finished count keeps Finished section visible even with 0 loaded finished items.
    const omittedOnly = panelSections([groups[0]!], 3);
    expect(omittedOnly.map((s) => s.id)).toEqual(["running", "finished"]);
  });
});
