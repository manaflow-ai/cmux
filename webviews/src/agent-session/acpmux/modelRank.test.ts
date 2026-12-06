// newestFirst orders a router's thousands of matches on a key (cmux#74194), so it reads each row's key and
// strength once and counts the strengths instead of sorting objects. Its order is the one the picker had:
// checked here against that implementation, kept as the reference, on Lawrence's router lists and the
// bundled catalog's names, for the queries the bench types and others.
import { describe, expect, test } from "bun:test";
import bundled from "../../../../web/data/model-catalog/snapshot.json";
import routers from "../../../test/fixtures/lawrence-router-models.json";
import { isDefaultChoice } from "./defaultChoice";
import { compareVersions, matchStrength, newestFirst, versionKey, type VersionKey } from "./modelRank";

const ALIAS_WORDS = new Set(["latest", "preview", "beta", "alpha", "exp", "experimental", "stable"]);
function lineOf(key: VersionKey, numbered: ReadonlySet<string>): string {
  if (key.version.length > 0) return key.line;
  const parts = key.line.split(" ");
  while (parts.length > 1 && ALIAS_WORDS.has(parts.at(-1)!)) {
    parts.pop();
    const line = parts.join(" ");
    if (numbered.has(line)) return line;
  }
  return key.line;
}

/** newestFirst before cmux#74194. */
function reference<T>(
  rows: readonly T[],
  nameOf: (row: T) => string,
  strength?: (row: T) => number,
  fixed?: (row: T) => boolean,
): readonly T[] {
  if (rows.length < 2) return rows;
  const items = rows.map((row, index) => ({
    row,
    index,
    key: versionKey(nameOf(row)),
    strength: strength?.(row) ?? 0,
  }));
  if (strength) items.sort((a, b) => a.strength - b.strength);
  const numbered = new Set(items.filter((item) => item.key.version.length > 0).map((item) => item.key.line));
  const lines = new Map<string, number[]>();
  items.forEach((item, at) => {
    if (isDefaultChoice({ id: "", name: nameOf(item.row) }) || fixed?.(item.row)) return;
    const line = `${item.strength}\u0000${lineOf(item.key, numbered)}`;
    const places = lines.get(line);
    if (places) places.push(at);
    else lines.set(line, [at]);
  });
  const ordered = [...items];
  for (const places of lines.values()) {
    if (places.length < 2) continue;
    const members = places.map((at) => items[at]!).sort((a, b) => compareVersions(a.key, b.key) || a.index - b.index);
    places.forEach((at, slot) => (ordered[at] = members[slot]!));
  }
  return ordered.every((item, at) => item.index === at) ? rows : ordered.map((item) => item.row);
}

const names = [
  ...routers.opencode,
  ...routers.pi,
  ...routers.pi.map((id) => `${id}-copy1`),
  ...(bundled as { harnesses: { models: { id: string; name?: string }[] }[] }).harnesses.flatMap((harness) =>
    harness.models.map((model) => model.name ?? model.id),
  ),
  "Default",
  "Claude Fable Latest",
  "Claude Fable 5",
  "Claude Fable 5.1",
  "DeepSeek R1",
  "DeepSeek V3",
  "GPT-6.1 Sol 2026-01-14",
  "GPT-6.1 Sol 2025-11",
];

describe("newestFirst", () => {
  test("orders as before, with and without strengths, on router and bundled names", () => {
    const rows = names.map((name, index) => ({ name, index }));
    const nameOf = (row: { name: string }) => row.name;
    expect(newestFirst(rows, nameOf)).toEqual(reference(rows, nameOf));
    for (const query of ["o", "op", "opus", "gpt 5", "fable", "pi", "claude 4", "sol", "copy1"]) {
      const words = query.split(" ");
      const strength = (row: { name: string }) => matchStrength(row.name, words);
      const subset = rows.filter((row) => strength(row) < 3 || row.index % 3 === 0);
      expect(newestFirst(subset, nameOf, strength), query).toEqual(reference(subset, nameOf, strength));
      const fixed = (row: { index: number }) => row.index % 7 === 0;
      expect(newestFirst(subset, nameOf, strength, fixed), query).toEqual(reference(subset, nameOf, strength, fixed));
      // Strengths that are no small whole numbers are sorted, not counted.
      const scaled = (row: { name: string }) => strength(row) - 0.5;
      expect(newestFirst(subset, nameOf, scaled), query).toEqual(reference(subset, nameOf, scaled));
    }
  });

  test("gives the same array back when nothing moves", () => {
    const rows = [{ name: "Opus 5" }, { name: "Opus 4" }, { name: "Sonnet 4" }];
    expect(newestFirst(rows, (row) => row.name)).toBe(rows);
  });
});
