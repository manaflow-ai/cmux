// The live line's `liveWait` is a new object on every snapshot (turns.ts `liveWait`). Its frame and
// its content's clone check compare it by what it says, so a streamed event that leaves its words
// as they were draws the line's frame nothing (virtualTranscriptModel.ts `SAME_FIELD`).
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { isRowClone, sameRowFrame } from "../src/agent-session/acpmux/virtualTranscriptModel";

const liveLine = (fields: Record<string, unknown>): AcpmuxRow =>
  ({ id: "thinking-live", kind: "thinking", version: 1, turnPhase: "running", ...fields }) as unknown as AcpmuxRow;

test("a new liveWait object with the same words keeps the frame and the clone", () => {
  const before = liveLine({ liveWait: { kind: "step", step: "Read App.tsx" } });
  const after = liveLine({ liveWait: { kind: "step", step: "Read App.tsx" } });
  expect(sameRowFrame({ row: before, top: 10 }, { row: after, top: 10 })).toBe(true);
  expect(isRowClone(before, after)).toBe(true);
});

test("a liveWait that says something else draws the frame again", () => {
  const before = liveLine({ liveWait: { kind: "step", step: "Read App.tsx" } });
  const after = liveLine({ liveWait: { kind: "step", step: "Read model.ts" } });
  expect(sameRowFrame({ row: before, top: 10 }, { row: after, top: 10 })).toBe(false);
  expect(isRowClone(before, after)).toBe(false);
  const next = liveLine({ liveWait: { kind: "next" } });
  expect(sameRowFrame({ row: before }, { row: next })).toBe(false);
});

test("a liveWait that appears or goes draws the frame again", () => {
  const without = liveLine({ liveWait: undefined });
  const withWait = liveLine({ liveWait: { kind: "prompt" } });
  expect(sameRowFrame({ row: without }, { row: withWait })).toBe(false);
  expect(sameRowFrame({ row: withWait }, { row: without })).toBe(false);
});
