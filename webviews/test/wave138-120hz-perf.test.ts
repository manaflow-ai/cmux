import { describe, expect, test } from "bun:test";
import { NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";
import { resolveEditorSettings, settingsForLanguage } from "../src/pages/editor/settings";
import {
  attributesOf,
  misfit,
  SNAPSHOT_THEME_GLOBAL,
  SNAPSHOT_VERSION,
  type ChatSnapshot,
} from "../src/agent-session/acpmux/chatSnapshot/shared";
import { homeCardStyle } from "../src/agent-session/shared/theme";

describe("Wave 138 120Hz perf optimizations", () => {
  test("NativeInfoActions boundedId preserves surrogate pairs without Array.from", () => {
    const actions = new NativeInfoActions();
    const shortId = actions.add("short.action", () => {});
    expect(shortId).toBe("short.action");

    // 199 ASCII chars + surrogate-pair emoji (2 UTF-16 units) + trailing chars
    const longId = "a".repeat(199) + "🚀" + "b".repeat(50);
    const key = actions.add(longId, () => {});
    const prefix = key.slice(0, key.indexOf("#"));
    expect(Array.from(prefix).length).toBe(200);
    expect(prefix.endsWith("🚀")).toBe(true);
    expect(actions.run(key)).toBe(true);
  });

  test("resolveEditorSettings and settingsForLanguage resolve hoisted option lists and overrides cleanly", () => {
    const resolved = resolveEditorSettings({
      fontWeight: "600",
      lineNumbers: "relative",
      renderWhitespace: "boundary",
      cursorStyle: "block",
      cursorBlinking: "smooth",
      renderLineHighlight: "gutter",
      matchBrackets: "near",
      cursorSmoothCaretAnimation: "explicit",
      multiCursorModifier: "ctrlCmd",
      quickSuggestions: { other: "off", comments: "on", strings: false },
      acceptSuggestionOnEnter: "smart",
      find: { seedSearchStringFromSelection: "selection" },
      autoSave: "afterDelay",
      accessibilitySupport: "on",
      guides: { indentation: false, bracketPairs: true },
      languages: {
        TypeScript: { tabSize: 2, insertSpaces: true },
        "bad id!": { tabSize: 8 },
      },
    });
    expect(resolved.fontWeight).toBe("600");
    expect(resolved.lineNumbers).toBe("relative");
    expect(resolved.quickSuggestions).toBe(true);
    expect(resolved.indentGuides).toBe(false);
    expect(resolved.bracketPairGuides).toBe(true);
    expect(resolved.languages.typescript?.tabSize).toBe(2);
    expect(resolved.languages["bad id!"]).toBeUndefined();

    const plain = resolveEditorSettings({});
    expect(settingsForLanguage(plain, "unknownlang")).toBe(plain);
    const ts = settingsForLanguage(resolved, "typescript");
    expect(ts.tabSize).toBe(2);
  });

  test("chatSnapshot attributesOf and misfit avoid Array.from and eager mismatch formatting", () => {
    const fakeEl = {
      attributes: [
        { name: "data-theme", value: "dark" },
        { name: "class", value: "root" },
      ],
    } as unknown as Element;
    expect(attributesOf(fakeEl)).toEqual({ "data-theme": "dark", class: "root" });

    const snap: ChatSnapshot = {
      v: SNAPSHOT_VERSION,
      html: "<div/>",
      width: 800,
      height: 600,
      root: { style: "color-scheme: dark;" },
      body: {},
      sheets: [],
      styles: [],
      theme: "dark-key",
      savedAt: 1,
    };
    const matchingDoc = {
      defaultView: { innerWidth: 800, innerHeight: 600, [SNAPSHOT_THEME_GLOBAL]: "dark-key" },
      documentElement: { style: { colorScheme: "dark" } },
    } as unknown as Document;
    expect(misfit(snap, matchingDoc)).toBeUndefined();

    const mismatchDoc = {
      defaultView: { innerWidth: 500, innerHeight: 400, [SNAPSHOT_THEME_GLOBAL]: "dark-key" },
      documentElement: { style: { colorScheme: "dark" } },
    } as unknown as Document;
    expect(misfit(snap, mismatchDoc)).toBe("size 500x400, drawn at 800x600");
  });

  test("homeCardStyle accepts valid values and rejects unknown ones", () => {
    expect(homeCardStyle("flat")).toBe("flat");
    expect(homeCardStyle("raised")).toBe("raised");
    expect(homeCardStyle("glass")).toBe("glass");
    expect(homeCardStyle("standard")).toBeNull();
  });
});
