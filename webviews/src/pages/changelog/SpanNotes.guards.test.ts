import { afterEach, describe, expect, jest, test } from "bun:test";
import type { PageClient } from "../shared/pageClient";
import { SPAN_SETTLE_MS, SpanNotes } from "./surface";

afterEach(() => {
  jest.useRealTimers();
});

describe("SpanNotes timer and dispose lifecycle guards", () => {
  test("dispose cancels pending settle timer and ignores late load resolution", async () => {
    jest.useFakeTimers();
    let resolveStart!: (value: unknown) => void;
    const pending = new Promise((resolve) => {
      resolveStart = resolve;
    });
    const client: PageClient = {
      call: async () => pending as never,
      subscribe: async () => () => {},
      handle: () => () => {},
    };
    let changes = 0;
    const spans = new SpanNotes(client, () => {
      changes += 1;
    });

    spans.notes({ from: "1.0.0", to: "1.1.0" });
    spans.dispose();

    jest.advanceTimersByTime(SPAN_SETTLE_MS + 100);
    expect(changes).toBe(0);
    expect(spans.settled).toBe(false);

    resolveStart({ builds: [] });
    await Promise.resolve();
    await Promise.resolve();
    expect(changes).toBe(0);
  });

  test("switching spans cancels prior settle timer so only the newest span settles", () => {
    jest.useFakeTimers();
    const client: PageClient = {
      call: () => new Promise(() => {}) as never,
      subscribe: async () => () => {},
      handle: () => () => {},
    };
    let changes = 0;
    const spans = new SpanNotes(client, () => {
      changes += 1;
    });

    spans.notes({ from: "1.0.0", to: "1.1.0" });
    jest.advanceTimersByTime(SPAN_SETTLE_MS - 100);
    // Switching span resets the settle window.
    spans.notes({ from: "1.0.0", to: "1.2.0" });
    jest.advanceTimersByTime(200);
    expect(changes).toBe(0);

    jest.advanceTimersByTime(SPAN_SETTLE_MS);
    expect(changes).toBe(1);
    spans.dispose();
  });
});
