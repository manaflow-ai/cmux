// l10n-allow-file: Wave 75 120Hz performance parity and allocation-guard tests.
import { afterEach, describe, expect, test } from "bun:test";
import { attachmentSource } from "../src/agent-session/acpmux/attachments";
import { lastModel, lastPick, rememberPick } from "../src/agent-session/acpmux/lastPick";
import { sameNewTabScreen } from "../src/agent-session/acpmux/newtab/adoption";
type NewTabHost = Parameters<typeof sameNewTabScreen>[1];
import { formatSceneDate } from "../src/apps/scene/sceneDate";
import { parseBezier } from "../src/ui/cubicBezier";

describe("Wave 75 120Hz perf optimizations", () => {
  const originalLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

  afterEach(() => {
    if (originalLocalStorage) Object.defineProperty(globalThis, "localStorage", originalLocalStorage);
    else delete (globalThis as { localStorage?: Storage }).localStorage;
  });

  describe("apps/scene/sceneDate: cached timezone validation and zero-array relative/offset formatting", () => {
    test("formats time, date, timer, relative, and offset styles and handles invalid timeZones cleanly", () => {
      const base = Date.UTC(2026, 10, 16, 12, 0, 0);
      expect(formatSceneDate("timer", base, base + 3_723_000)).toBe("1:02:03");
      expect(formatSceneDate("timer", base, base + 65_000)).toBe("1:05");
      expect(formatSceneDate("relative", base, base + 7_380_000, { locale: "en-US" })).toContain("2");
      expect(formatSceneDate("relative", base, base, { locale: "en-US" })).toContain("0");
      expect(formatSceneDate("offset", base + 7_200_000, base, { locale: "en-US" })).toContain("+2");
      expect(formatSceneDate("offset", base - 180_000, base, { locale: "en-US" })).toContain("-3");
      // Invalid timeZone falls back gracefully without throwing and stays cached.
      const t1 = formatSceneDate("time", base, base, { locale: "en-US", timeZone: "Invalid/Zone_Test" });
      const t2 = formatSceneDate("time", base, base, { locale: "en-US", timeZone: "Invalid/Zone_Test" });
      expect(t1).toBe(t2);
      expect(t1.length).toBeGreaterThan(0);
    });
  });

  describe("acpmux/newtab/adoption: zero-Object.entries deep equality in sameNewTabScreen", () => {
    test("ignores inputToken/omnibar/start/startAs while comparing nested fields without Object.entries", () => {
      const originalEntries = Object.entries;
      let entriesCalls = 0;
      Object.entries = ((obj: object) => {
        entriesCalls += 1;
        return originalEntries(obj);
      }) as typeof Object.entries;

      try {
        const a = {
          inputToken: "tok-1",
          omnibar: { tabs: [], workspaces: [] },
          start: { cwd: "/a" },
          harnesses: ["claude", "codex"],
          meta: { alpha: 1, beta: undefined, nested: { x: true, y: "ok" } },
        } as unknown as NewTabHost;

        const b = {
          inputToken: "tok-2",
          omnibar: { tabs: [{ id: "1" }], workspaces: [] },
          start: { cwd: "/b" },
          startAs: { harness: "claude" },
          harnesses: ["claude", "codex"],
          meta: { nested: { y: "ok", x: true }, alpha: 1 },
        } as unknown as NewTabHost;

        expect(sameNewTabScreen(a, b)).toBe(true);

        const c = {
          ...b,
          meta: { nested: { y: "changed", x: true }, alpha: 1 },
        } as unknown as NewTabHost;
        expect(sameNewTabScreen(a, c)).toBe(false);

        // Replacing an already-applied startAs must return false.
        const aWithStartAs = { ...a, startAs: { harness: "codex" } } as unknown as NewTabHost;
        expect(sameNewTabScreen(aWithStartAs, b)).toBe(false);

        expect(entriesCalls).toBe(0);
      } finally {
        Object.entries = originalEntries;
      }
    });
  });

  describe("acpmux/lastPick: zero-entries record tail trimming and direct JSON read", () => {
    test("remembers picks across folders and harnesses with exact read/write parity", () => {
      const map = new Map<string, string>();
      const storage: Storage = {
        get length() {
          return map.size;
        },
        clear() {
          map.clear();
        },
        getItem(k) {
          return map.get(k) ?? null;
        },
        key() {
          return null;
        },
        removeItem(k) {
          map.delete(k);
        },
        setItem(k, v) {
          map.set(k, String(v));
        },
      };
      Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true, writable: true });

      rememberPick({ harness: "claude", model: "opus" }, "/repo/a", async () => {});
      expect(lastPick("/repo/a")).toEqual({ harness: "claude", model: "opus" });

      rememberPick({ harness: "codex", model: "gpt-5" }, "/repo/b", async () => {});
      expect(lastPick("/repo/b")).toEqual({ harness: "codex", model: "gpt-5" });
      expect(lastPick("/repo/a")).toEqual({ harness: "claude", model: "opus" });
      expect(lastModel("claude", "/repo/a")).toBe("opus");
      expect(lastModel("codex", "/repo/b")).toBe("gpt-5");

      // Mutate storage raw payload slightly (extra whitespace) to force read() JSON re-parse path.
      const prevRaw = map.get("cmux.acpmux.lastPick");
      if (prevRaw) map.set("cmux.acpmux.lastPick", ` ${prevRaw} `);
      expect(lastPick("/repo/a")).toEqual({ harness: "claude", model: "opus" });
      expect(lastPick("/repo/b")).toEqual({ harness: "codex", model: "gpt-5" });
    });
  });

  describe("acpmux/attachments: zero-Array.from codepoint length check in attachmentSource", () => {
    test("validates 64-codepoint emoji names and rejects 65-codepoint names without Array.from", () => {
      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;

      try {
        const sixtyFourEmoji = "😀".repeat(64);
        const sixtyFiveEmoji = "😀".repeat(65);
        expect(
          attachmentSource({ name: `  ${sixtyFourEmoji}  `, bundleId: "com.google.Chrome", site: "example.com" }),
        ).toEqual({
          name: sixtyFourEmoji,
          bundleId: "com.google.Chrome",
          site: "example.com",
        });
        expect(attachmentSource({ name: sixtyFiveEmoji })).toBeUndefined();
        expect(attachmentSource({ name: "   " })).toBeUndefined();
        expect(attachmentSource({ name: "Chrome" })).toEqual({ name: "Chrome" });
        expect(arrayFromCalls).toBe(0);
      } finally {
        Array.from = originalFrom;
      }
    });
  });

  describe("ui/cubicBezier: single-pass parseBezier without split/filter/map arrays", () => {
    test("parses valid cubic-bezier strings and rejects malformed or out-of-range inputs", () => {
      expect(parseBezier("cubic-bezier(0.2, 0.6, 0.1, 1)")).toEqual([0.2, 0.6, 0.1, 1]);
      expect(parseBezier("  0.25, -0.5, 0.75, 1.5  ")).toEqual([0.25, -0.5, 0.75, 1.5]);
      expect(parseBezier("0.1 0.2 0.3 0.4")).toEqual([0.1, 0.2, 0.3, 0.4]);
      expect(parseBezier("cubic-bezier(0.1, 0.2, 0.3)")).toBeUndefined();
      expect(parseBezier("cubic-bezier(0.1, 0.2, 0.3, 0.4, 0.5)")).toBeUndefined();
      expect(parseBezier("cubic-bezier(-0.1, 0.2, 0.3, 0.4)")).toBeUndefined();
      expect(parseBezier("cubic-bezier(0.1, 2.5, 0.3, 0.4)")).toBeUndefined();
      expect(parseBezier("cubic-bezier(0.1, NaN, 0.3, 0.4)")).toBeUndefined();
      expect(parseBezier("")).toBeUndefined();
    });
  });
});
