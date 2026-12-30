import { describe, expect, test } from "bun:test";
import {
  nativeSessionInfoDrawn,
  runNativeSessionInfoAction,
  setNativeSessionInfoActions,
  setNativeSessionInfoHost,
} from "../src/agent-session/acpmux/session-info/native/host";
import { moved, reordered } from "../src/agent-session/acpmux/composer/stripReorder";
import { searchWords, shellEntry, shortHost, type ScreenRow } from "../src/agent-session/acpmux/newtab/screenModel";
import { promptRoot } from "../src/agent-session/acpmux/direct";

describe("Wave 161 120Hz perf regressions", () => {
  describe("native/host", () => {
    test("validates rect coordinates without array allocation and toggles host flag cleanly", () => {
      let ran: { id: string; rect?: unknown } | undefined;
      setNativeSessionInfoActions({
        runs: new Map(),
        add: () => "",
        run: (id, rect) => {
          ran = { id, rect };
          return true;
        },
      } as unknown as Parameters<typeof setNativeSessionInfoActions>[0]);
      runNativeSessionInfoAction({ id: "open-diff", rect: { left: 10, top: 20, right: 50, bottom: 60 } });
      expect(ran).toEqual({ id: "open-diff", rect: { left: 10, top: 20, right: 50, bottom: 60 } });

      ran = undefined;
      runNativeSessionInfoAction({ id: "bad-rect", rect: { left: 10, top: Number.NaN, right: 50, bottom: 60 } });
      expect(ran).toBeUndefined();

      setNativeSessionInfoHost(true);
      expect(nativeSessionInfoDrawn()).toBe(true);
      setNativeSessionInfoHost(false);
      expect(nativeSessionInfoDrawn()).toBe(false);
      setNativeSessionInfoActions(undefined);
    });
  });

  describe("stripReorder", () => {
    test("moved and reordered move targets without Map or intermediate id arrays", () => {
      expect(moved(["a", "b", "c", "d"], "c", 0)).toEqual(["c", "a", "b", "d"]);
      expect(moved(["a", "b", "c"], "missing", 1)).toEqual(["a", "b", "c"]);
      const items = [
        { id: "a", n: 1 },
        { id: "b", n: 2 },
        { id: "c", n: 3 },
      ];
      expect(reordered(items, "c", 0)).toEqual([items[2], items[0], items[1]]);
      expect(reordered(items, "a", 99)).toEqual([items[1], items[2], items[0]]);
      expect(reordered(items, "nope", 1)).toEqual(items);
    });
  });

  describe("screenModel", () => {
    test("searchWords drops empty search rows, shortHost strips file scheme, shellEntry trims lead whitespace", () => {
      const rows: ScreenRow[] = [
        { type: "search", text: "  hello  " },
        { type: "search", text: "   " },
        { type: "ask", text: "keep", harness: "claude", agent: "Claude" },
      ];
      expect(searchWords(rows, (s) => s)).toEqual([
        { type: "search", text: "hello" },
        { type: "ask", text: "keep", harness: "claude", agent: "Claude" },
      ]);
      expect(shortHost("FILE:///Users/dev/notes.md")).toBe("/Users/dev/notes.md");
      expect(shortHost("https://www.example.com/docs/")).toBe("example.com");
      expect(shellEntry("", "!   git status", false)).toEqual({ command: "git status" });
    });
  });

  describe("direct promptRoot", () => {
    test("strips trailing resume suffix via hoisted regex", () => {
      expect(promptRoot("prompt-abc~resume-2")).toBe("prompt-abc");
      expect(promptRoot("prompt-abc")).toBe("prompt-abc");
    });
  });
});
