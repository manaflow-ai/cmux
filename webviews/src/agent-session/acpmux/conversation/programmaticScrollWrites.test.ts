import { describe, expect, test } from "bun:test";
import { ProgrammaticScrollWriteTracker } from "./programmaticScrollWrites";

describe("ProgrammaticScrollWriteTracker", () => {
  test("keeps a delayed anchor write attributable until its echo arrives", () => {
    const writes = new ProgrammaticScrollWriteTracker();
    writes.record(1_200, 0, true);

    const match = writes.find(1_200, 10_000, false, 240);

    expect(match).toBe(0);
    writes.consumeThrough(match);
    expect(writes.find(1_200, 10_001, false, 240)).toBe(-1);
  });

  test("expires ordinary writes after the grace window", () => {
    const writes = new ProgrammaticScrollWriteTracker();
    writes.record(1_200, 0);

    expect(writes.find(1_200, 241, false, 240)).toBe(-1);
    expect(writes.find(1_200, 241, true, 240)).toBe(0);
  });

  test("keeps the late anchor match when an older ordinary write expires", () => {
    const writes = new ProgrammaticScrollWriteTracker();
    writes.record(1_200, 0);
    writes.record(1_600, 10, true);

    expect(writes.find(1_200, 1_000, false, 240)).toBe(-1);
    expect(writes.find(1_600, 1_000, false, 240)).toBe(1);
  });

  test("clearing writes drops delayed anchor ownership after user input", () => {
    const writes = new ProgrammaticScrollWriteTracker();
    writes.record(1_200, 0, true);
    writes.clear();

    expect(writes.find(1_200, 10_000, false, 240)).toBe(-1);
  });
});
