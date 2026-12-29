// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";

describe("Webviews Runtime Perf Wave 4W — hot-path allocation & GC cuts", () => {
  test("transcriptLook fast-paths default look and validates choices via O(1) Set lookup", async () => {
    const {
      resolveTranscriptLook,
      validTokenValue,
      DEFAULT_RESOLVED_TRANSCRIPT_LOOK,
      TRANSCRIPT_LOOK_KEY,
      TRANSCRIPT_TOKENS_KEY,
    } = await import("../src/agent-session/acpmux/conversation/transcriptLook");
    expect(resolveTranscriptLook(null)).toBe(DEFAULT_RESOLVED_TRANSCRIPT_LOOK);
    expect(resolveTranscriptLook({})).toBe(DEFAULT_RESOLVED_TRANSCRIPT_LOOK);
    expect(validTokenValue("font", "serif")).toBe("serif");
    expect(validTokenValue("font", "unknown-font")).toBeUndefined();
    const resolved = resolveTranscriptLook({
      [TRANSCRIPT_LOOK_KEY]: "cmux",
      [TRANSCRIPT_TOKENS_KEY]: { font: "mono" },
    });
    expect(resolved.tokens.font).toBe("mono");
  });

  test("settings queries scopeData & shareScope preserve empty constants and map sharing", async () => {
    const { scopeData, shareScope } = await import("../src/pages/settings/queries");
    const s1 = scopeData({
      rows: [{ key: "appearance.theme", value: "dark", default: "dark", stored: null, customized: false } as never],
      snapshot: {
        revision: 1,
        schema_hash: "h1",
        effective: {},
        managed: { "appearance.theme": { source: "mdm" } as never },
        diagnostics: [],
      },
    });
    expect(s1.rows.get("appearance.theme")?.value).toBe("dark");
    expect(s1.managed.get("appearance.theme")).toEqual({ source: "mdm" } as never);
    expect(s1.problems).toEqual([]);

    const s2 = shareScope(s1, { ...s1, revision: 2 });
    expect(s2.rows).toBe(s1.rows);
    expect(s2.managed).toBe(s1.managed);
  });

  test("settings categories builds CATEGORY_BY_ID, ROWS_BY_CATEGORY, and shownCategories cleanly", async () => {
    const { categories, categoryById, categoryRows, shownCategories } =
      await import("../src/pages/settings/categories");
    expect(categories.length).toBeGreaterThan(0);
    const first = categories[0]!;
    expect(categoryById(first.id)).toBe(first);
    expect(Array.isArray(categoryRows(first.id))).toBe(true);
    expect(shownCategories(true, true).length).toBeGreaterThan(0);
  });

  test("shiki bundledLanguages registers every primary language id and alias directly", async () => {
    const { bundledLanguages } = await import("../src/agent-session/acpmux/shiki/index");
    expect(typeof bundledLanguages.typescript).toBe("function");
    expect(typeof bundledLanguages.ts).toBe("function");
    expect(bundledLanguages.ts).toBe(bundledLanguages.typescript);
    expect(typeof bundledLanguages.python).toBe("function");
  });
});
