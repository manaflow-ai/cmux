import { describe, expect, test } from "bun:test";
import { harnessToolLabel } from "../src/agent-session/acpmux/harnessToolLabels";
import { lastNewChatPlace, rememberNewChatPlace } from "../src/agent-session/acpmux/lastNewChatPlace";
import { lostPromptSlot } from "../src/agent-session/acpmux/lostPrompt";
import { readSteerLog, recordSteer } from "../src/agent-session/acpmux/steerQueue/log";
import {
  MAX_TOOL_INPUT_CACHE,
  parseToolInputObject,
  resetToolInputCacheForTests,
  toolInputCacheSizeForTests,
} from "../src/agent-session/acpmux/toolInputCache";
import { canonicalCall } from "../src/agent-session/acpmux/toolNames";
import { editedPaths } from "../src/agent-session/acpmux/toolPaths";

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

function makeStorage() {
  const data = new Map<string, string>();
  let writes = 0;
  return {
    get writes() {
      return writes;
    },
    getItem(key: string): string | null {
      return data.has(key) ? data.get(key)! : null;
    },
    setItem(key: string, value: string): void {
      writes += 1;
      data.set(key, value);
    },
    removeItem(key: string): void {
      data.delete(key);
    },
  };
}

describe("Wave 53 — Shared toolInputCache LRU, zero-parse lostPrompt, and memoized storage stores", () => {
  test("toolNames, toolPaths, and harnessToolLabels share 1 cached JSON.parse per tool inputSummary and enforce 512 LRU bound", () => {
    resetToolInputCacheForTests();
    const parse = spyJsonParse();
    try {
      const summary = JSON.stringify({ file_path: "src/app.ts", skill: "code-review" });
      const tool = {
        id: "c1",
        title: "Edit src/app.ts",
        kind: "edit",
        status: "completed" as const,
        inputSummary: summary,
      };
      const t = ((key: string, vars?: Record<string, string>) => `${key}:${vars?.name ?? ""}`) as Parameters<
        typeof harnessToolLabel
      >[0];

      for (let i = 0; i < 50; i += 1) {
        expect(canonicalCall(tool)?.tool).toBe("edit");
        expect(editedPaths(tool)).toEqual(["src/app.ts"]);
        expect(harnessToolLabel(t, tool, "Skill")).toBe("tools.skill.done:code-review");
      }
      // 150 calls across 3 modules share a single JSON.parse.
      expect(parse.calls).toBe(1);

      // Non-JSON plain-text summaries skip JSON.parse in O(1) without throwing.
      parse.reset();
      for (let i = 0; i < 50; i += 1) {
        expect(parseToolInputObject("notes.txt")).toBeUndefined();
      }
      expect(parse.calls).toBe(0);

      // Bounded LRU cap enforced.
      for (let i = 0; i < MAX_TOOL_INPUT_CACHE + 100; i += 1) {
        parseToolInputObject(`{"idx":${i}}`);
      }
      expect(toolInputCacheSizeForTests()).toBe(MAX_TOOL_INPUT_CACHE);
    } finally {
      parse.restore();
      resetToolInputCacheForTests();
    }
  });

  test("lostPrompt forgetShown and take perform 0 JSON.parse calls", () => {
    const store = lostPromptSlot();
    for (let i = 0; i < 20; i += 1) {
      store.keep(`session-${i}`, `prompt-${i}`, `hello ${i}`, []);
    }
    const parse = spyJsonParse();
    try {
      const shown = store.forgetShown((sessionId) => sessionId === "session-3" || sessionId === "session-7");
      expect(shown).toEqual(["prompt-3", "prompt-7"]);
      expect(store.take("session-5", "different text", [])).toBeUndefined();
      expect(store.take("session-5", "hello 5", [])).toBeUndefined();
      expect(store.take("session-6", "hello 6", [])).toBe("prompt-6");
      expect(parse.calls).toBe(0);
    } finally {
      parse.restore();
    }
  });

  test("lastNewChatPlace and steerQueue/log memoize unchanged reads with write-through caching", () => {
    const storage = makeStorage();
    const parse = spyJsonParse();
    try {
      rememberNewChatPlace({ kind: "cloud" }, storage);
      expect(storage.writes).toBe(1);
      parse.reset();
      for (let i = 0; i < 50; i += 1) {
        expect(lastNewChatPlace(storage)).toEqual({ kind: "cloud" });
      }
      expect(parse.calls).toBe(0);

      const log = recordSteer([], { sessionId: "s1", act: "steer", at: 100, text: "focus" }, storage);
      expect(log).toHaveLength(1);
      // Mutating returned record from recordSteer must not corrupt cached entries.
      log[0]!.text = "mutated-after-record";
      parse.reset();
      for (let i = 0; i < 50; i += 1) {
        const read = readSteerLog(storage);
        expect(read).toHaveLength(1);
        expect(read[0]!.text).toBe("focus");
        // Mutating returned record from readSteerLog must not corrupt cached entries.
        read[0]!.text = "mutated-after-read";
      }
      expect(parse.calls).toBe(0);
    } finally {
      parse.restore();
    }
  });
});
