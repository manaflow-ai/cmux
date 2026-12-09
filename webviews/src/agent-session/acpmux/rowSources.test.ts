// l10n-allow-file: test fixtures.
// A drawn row names the snapshot row it came from through every copy between them (rowSources.ts).
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "./model";
import { noteRowCopy, rowCopyOf } from "./rowSources";

const row = (id: string): AcpmuxRow => ({ id, version: 1, at: 1_000, kind: "activity" });

test("a row that is no copy has no source", () => {
  expect(rowCopyOf(row("a"))).toBeUndefined();
});

test("a copy of a copy names the snapshot row, two hops and three", () => {
  const origin = row("a");
  const once = row("a");
  const twice = row("a");
  const thrice = row("a");
  noteRowCopy(once, origin);
  noteRowCopy(twice, once);
  noteRowCopy(thrice, twice);
  expect(rowCopyOf(once)).toBe(origin);
  expect(rowCopyOf(twice)).toBe(origin);
  expect(rowCopyOf(thrice)).toBe(origin);
});

test("a chain that comes back on itself ends instead of looping", () => {
  const a = row("a");
  const b = row("b");
  const c = row("c");
  noteRowCopy(a, b);
  noteRowCopy(b, c);
  noteRowCopy(c, a);
  expect([a, b, c]).toContain(rowCopyOf(a)!);
  expect([a, b, c]).toContain(rowCopyOf(c)!);
});
