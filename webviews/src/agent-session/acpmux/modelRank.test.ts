// newestFirst orders a router's thousands of matches on a key (cmux#74194), so it reads each row's key and
// strength once and counts the strengths instead of sorting objects. Its order is the one the picker had:
// checked here against that implementation, kept as the reference, on Lawrence's router lists and the
// bundled catalog's names, for the queries the bench types and others.
import { describe, expect, test } from "bun:test";
import bundled from "../../../../web/data/model-catalog/snapshot.json";
import routers from "../../../test/fixtures/lawrence-router-models.json";
import { isDefaultChoice } from "./defaultChoice";
import {
  compareVersions,
  matchStrength,
  newestFirst,
  newestFirstInPlaces,
  versionKey,
  type VersionKey,
} from "./modelRank";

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

/** newestFirstInPlaces before cmux#74194: each shown row looked through every folded row. */
function referenceInPlaces<T>(
  shown: readonly T[],
  more: readonly T[],
  nameOf: (row: T) => string,
  options: { fixed?: (row: T) => boolean; keep?: (row: T) => boolean } = {},
): { shown: T[]; more: T[] } {
  const fixed = (row: T) => options.fixed?.(row) ?? false;
  const bigger = (a: readonly number[], b: readonly number[]) => {
    for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
      const difference = (a[index] ?? -1) - (b[index] ?? -1);
      if (difference !== 0) return difference > 0;
    }
    return false;
  };
  const top = [...reference(shown, nameOf, undefined, fixed)];
  let rest = [...reference(more, nameOf, undefined, fixed)];
  const detail = (row: T) => nameOf(row).split(" · ")[1] ?? "";
  let moved = false;
  for (let at = 0; at < top.length; at += 1) {
    const row = top[at]!;
    const key = versionKey(nameOf(row));
    if (fixed(row) || key.version.length === 0) continue;
    let best = -1;
    rest.forEach((candidate, index) => {
      const other = versionKey(nameOf(candidate));
      if (fixed(candidate) || other.line !== key.line || detail(candidate) !== detail(row)) return;
      if (!bigger(other.version, key.version)) return;
      if (best < 0 || compareVersions(other, versionKey(nameOf(rest[best]!))) < 0) best = index;
    });
    if (best < 0) continue;
    top[at] = rest[best]!;
    moved = true;
    if (options.keep?.(row)) {
      rest.splice(best, 1);
      top.splice(at + 1, 0, row);
      at += 1;
    } else rest[best] = row;
  }
  if (moved) rest = [...reference(rest, nameOf, undefined, fixed)];
  return { shown: top, more: rest };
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

describe("newestFirstInPlaces", () => {
  // A router's tab without a menu shows each family's newest model and folds the rest: hundreds shown,
  // thousands folded (cmux#74194, a catalog ten times Lawrence's). Each shown row looked through every
  // folded row, reading its name each time: millions of reads, and the garbage they made filled the
  // page's heap as the menu opened, so its first full collection fell on a key.
  const detailed = names.flatMap((name, index) => (index % 11 === 0 ? [name, `${name} · 1M context`] : [name]));
  const rows = detailed.map((name, index) => ({ name, index }));
  const shown = rows.filter((row) => row.index % 9 === 0 || /\b5\.1\b|\b4\b/.test(row.name));
  const more = rows.filter((row) => !shown.includes(row));
  const fixed = (row: { index: number; name: string }) => row.index % 13 === 0 || row.name === "Default";
  const keep = (row: { index: number }) => row.index % 17 === 0;

  test("gives the order it gave before, with fixed and kept rows", () => {
    const nameOf = (row: { name: string }) => row.name;
    expect(newestFirstInPlaces(shown, more, nameOf)).toEqual(referenceInPlaces(shown, more, nameOf));
    expect(newestFirstInPlaces(shown, more, nameOf, { fixed })).toEqual(
      referenceInPlaces(shown, more, nameOf, { fixed }),
    );
    expect(newestFirstInPlaces(shown, more, nameOf, { fixed, keep })).toEqual(
      referenceInPlaces(shown, more, nameOf, { fixed, keep }),
    );
    // Some rows did move, or this would test nothing.
    const plain = referenceInPlaces(shown, more, nameOf, { fixed, keep });
    expect(plain.shown.filter((row) => !shown.includes(row)).length).toBeGreaterThan(10);
  });

  test("reads each row's name a few times, not once for each shown row", () => {
    let reads = 0;
    const nameOf = (row: { name: string }) => {
      reads += 1;
      return row.name;
    };
    let checks = 0;
    const counted = (row: { index: number; name: string }) => {
      checks += 1;
      return fixed(row);
    };
    newestFirstInPlaces(shown, more, nameOf, { fixed: counted, keep });
    const total = shown.length + more.length;
    expect(shown.length).toBeGreaterThan(300);
    expect(reads).toBeLessThanOrEqual(8 * total);
    expect(checks).toBeLessThanOrEqual(4 * total);
  });
});
