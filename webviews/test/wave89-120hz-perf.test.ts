import { describe, expect, test } from "bun:test";
import { valueText } from "../src/pages/settings/format";
import { filterRows, phase1CustomPlaces } from "../src/pages/settings/search";
import type { SchemaRow } from "../src/pages/settings/schema";

const MAP_ROW = {
  key: "browser.siteEngines",
  section: "browser",
  kind: "object",
  title: { text: "Site engines" },
  summary: { text: "Engine overrides per site" },
  default_label: { text: "None" },
} as unknown as SchemaRow;

describe("Wave 89 — settings search & valueText allocation-free parity", () => {
  test('valueText matches Object.entries(value).flat().join(" ") across edge cases', () => {
    const proto = { inherited: "should-not-appear" };
    const withProto = Object.assign(Object.create(proto), { "spotify.com": "webkit" });
    const samples: Record<string, unknown>[] = [
      {},
      { "spotify.com": "webkit" },
      { "spotify.com": "webkit", "github.com": "chromium" },
      { a: null, b: undefined, c: 0, d: false },
      { a: [1, 2], b: [] },
      withProto,
    ];
    for (const sample of samples) {
      expect(valueText(MAP_ROW, sample)).toBe(Object.entries(sample).flat().join(" "));
    }
  });

  test("filterRows handles exact, fuzzy fallback, within narrowing, and empty query", () => {
    const noValues = () => undefined;
    expect(filterRows({ query: "   ", valueOf: noValues })).toEqual([]);
    const exact = filterRows({ query: "theme", valueOf: noValues });
    expect(exact.length).toBeGreaterThan(0);
    for (const group of exact) {
      expect(group.rows.length).toBeGreaterThan(0);
      expect(group.rows).toEqual(group.groups.flatMap((g) => g.rows));
    }
    const fuzzy = filterRows({ query: "thmee", valueOf: noValues });
    expect(fuzzy.length).toBeGreaterThan(0);
    const narrowed = filterRows({ query: "theme", valueOf: noValues, within: exact });
    expect(narrowed.length).toBeGreaterThan(0);
    expect(phase1CustomPlaces().length).toBeGreaterThan(0);
  });
});
