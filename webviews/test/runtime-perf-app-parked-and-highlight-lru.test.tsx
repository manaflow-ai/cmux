import { afterAll, expect, test } from "bun:test";
import { installDom } from "../src/pages/settings/testDom";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { watchFirstLoad } from "../src/agent-session/acpmux/firstLoadWatch";
import { browserEnv } from "../src/agent-session/acpmux/chatPerfCapture";
import { CodeHighlighter } from "../src/pages/markdown/highlight";

const restore = installDom();
afterAll(() => {
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  return restore();
});

const flushMicrotasks = async () => {
  for (let i = 0; i < 8; i += 1) await Promise.resolve();
};

test("watchFirstLoad skips starting while parked and finishes immediately on data-cmux-page-hidden", async () => {
  const prevRaf = window.requestAnimationFrame;
  const prevCaf = window.cancelAnimationFrame;
  const scheduled = new Map<number, FrameRequestCallback>();
  let nextId = 1;
  let cancelled = 0;
  window.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    const id = nextId++;
    scheduled.set(id, cb);
    return id;
  }) as typeof window.requestAnimationFrame;
  window.cancelAnimationFrame = ((id: number) => {
    if (scheduled.delete(id)) cancelled += 1;
  }) as typeof window.cancelAnimationFrame;

  try {
    // Parked at mount -> schedules nothing.
    document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    watchFirstLoad(window, () => {});
    expect(scheduled.size).toBe(0);

    // Visible at mount -> schedules frame, then parking cancels it immediately.
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    watchFirstLoad(window, () => {});
    expect(scheduled.size).toBe(1);

    document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await flushMicrotasks();
    expect(scheduled.size).toBe(0);
    expect(cancelled).toBeGreaterThanOrEqual(1);
  } finally {
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    window.requestAnimationFrame = prevRaf;
    window.cancelAnimationFrame = prevCaf;
  }
});

test("chatPerfCapture browserEnv reports hidden and notifies on data-cmux-page-hidden toggles", async () => {
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  const env = browserEnv();
  const seen: string[] = [];
  const stop = env.onVisibilityChange(() => seen.push(env.visibility()));
  try {
    expect(env.visibility()).toBe("visible");
    document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await flushMicrotasks();
    expect(env.visibility()).toBe("hidden");

    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushMicrotasks();
    expect(env.visibility()).toBe("visible");
    expect(seen).toEqual(["hidden", "visible"]);
  } finally {
    stop();
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  }
});

test("CodeHighlighter evicts only the least-recently-used entry past 500 instead of clearing all entries", () => {
  const hl = new CodeHighlighter([]);
  let tokenizeCalls = 0;
  const fakeCore = {
    codeToTokens: (code: string) => {
      tokenizeCalls += 1;
      return {
        tokens: [
          [
            {
              offset: 0,
              content: code,
              htmlStyle: { "--shiki-light": "#111", "--shiki-dark": "#eee" },
            },
          ],
        ],
      };
    },
  };
  const internal = hl as unknown as { highlighter: unknown; loaded: Set<string> };
  internal.highlighter = fakeCore;
  internal.loaded.add("ts");

  // Fill to capacity (500 entries).
  for (let i = 0; i < 500; i += 1) {
    hl.tokens(`const x = ${i};`, "ts", () => {});
  }
  expect(tokenizeCalls).toBe(500);

  // Touch entry 0 so it becomes most-recently-used (entry 1 is now LRU).
  hl.tokens("const x = 0;", "ts", () => {});
  expect(tokenizeCalls).toBe(500);

  // Inserting entry 500 evicts entry 1, NOT entry 0 and NOT all 500 entries.
  hl.tokens("const x = 500;", "ts", () => {});
  expect(tokenizeCalls).toBe(501);

  // Entry 0 and entry 499 are still cached (0 extra calls).
  hl.tokens("const x = 0;", "ts", () => {});
  hl.tokens("const x = 499;", "ts", () => {});
  expect(tokenizeCalls).toBe(501);

  // Entry 1 was evicted, so asking for it re-tokenizes once.
  hl.tokens("const x = 1;", "ts", () => {});
  expect(tokenizeCalls).toBe(502);
});
