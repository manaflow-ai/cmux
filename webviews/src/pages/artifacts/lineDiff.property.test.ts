// Differential property for the #84160 Myers line diff: for any pair of texts, the hunks are a valid
// edit script (context and removed lines rebuild the old text, context and added lines the new one)
// and it is never longer than the pre-#84160 LCS diff kept in lineDiff.reference.ts. When the old
// diff was exact (its middle fit in the LCS table) the new one has the same, minimal, length.
//
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
// FC_NUM_RUNS raises the run count (PR CI: 200; the scheduled job sets more).
import { expect, test } from "bun:test";
import fc from "fast-check";
import { lineHunks, type DiffHunk } from "./lineDiff";
import { lineHunksReference } from "./lineDiff.reference";

const numRuns = Number(process.env.FC_NUM_RUNS ?? 200) || 200;
/// Every line in one hunk: the whole edit script.
const WHOLE = Number.MAX_SAFE_INTEGER;

type Side = { text: string; noNewline: boolean }[];
function split(text: string): Side {
  if (!text) return [];
  const parts = text.split("\n");
  const ends = parts.at(-1) === "";
  if (ends) parts.pop();
  return parts.map((part, index) => ({ text: part, noNewline: !ends && index === parts.length - 1 }));
}

function sides(hunks: readonly DiffHunk[]): { before: Side; after: Side; edits: number } {
  const before: Side = [];
  const after: Side = [];
  let edits = 0;
  for (const hunk of hunks)
    for (const line of hunk) {
      const entry = { text: line.text, noNewline: Boolean(line.noNewline) };
      if (line.type !== "add") before.push(entry);
      if (line.type !== "del") after.push(entry);
      if (line.type !== "context") edits += 1;
    }
  return { before, after, edits };
}

// Few distinct lines, so texts share many lines in many orders (the hard case for a diff), with and
// without a final newline.
const line = fc.constantFrom("a", "b", "c", "d", "", "}", "  x", "a ");
const text = fc
  .tuple(fc.array(line, { maxLength: 60 }), fc.boolean())
  .map(([lines, newline]) => lines.join("\n") + (newline && lines.length ? "\n" : ""));
// An edit of a text: drop, insert, replace or move lines, so most of it stays in common.
const pair = fc
  .tuple(
    text,
    fc.array(fc.tuple(fc.constantFrom("drop", "insert", "replace", "move"), fc.nat(), fc.nat(), line), {
      maxLength: 12,
    }),
    fc.boolean(),
  )
  .map(([before, edits, newline]) => {
    const lines = before.split("\n");
    for (const [kind, at, to, value] of edits) {
      const i = lines.length ? at % lines.length : 0;
      if (kind === "drop") lines.splice(i, 1);
      else if (kind === "insert") lines.splice(i, 0, value);
      else if (kind === "replace") lines[i] = value;
      else if (lines.length) lines.splice(to % lines.length, 0, ...lines.splice(i, 1));
    }
    return [before, lines.join("\n") + (newline ? "\n" : "")] as const;
  });

test("lineHunks is a valid edit script never longer than the pre-#84160 LCS diff", () => {
  fc.assert(
    fc.property(fc.oneof(pair, fc.tuple(text, text)), ([before, after]) => {
      const got = sides(lineHunks(before, after, WHOLE));
      const want = sides(lineHunksReference(before, after, WHOLE));
      if (got.edits === 0) expect(before).toBe(after);
      else {
        expect(got.before).toEqual(split(before));
        expect(got.after).toEqual(split(after));
      }
      // These texts' middles always fit the old LCS table, so the old diff is the minimal one.
      expect(got.edits).toBe(want.edits);
    }),
    { numRuns },
  );
});

test("hunks with the default context hold the same changed lines as the whole script", () => {
  fc.assert(
    fc.property(pair, ([before, after]) => {
      const whole = lineHunks(before, after, WHOLE)
        .flat()
        .filter((line) => line.type !== "context");
      const hunks = lineHunks(before, after)
        .flat()
        .filter((line) => line.type !== "context");
      expect(hunks).toEqual(whole);
    }),
    { numRuns },
  );
});
