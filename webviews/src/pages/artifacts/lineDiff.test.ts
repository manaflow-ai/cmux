import { describe, expect, test } from "bun:test";
import { lineHunks, type DiffHunk } from "./lineDiff";

type Line = { text: string; noNewline: boolean };

function splitLines(text: string): Line[] {
  if (!text) return [];
  const parts = text.split("\n");
  const ends = parts.at(-1) === "";
  if (ends) parts.pop();
  return parts.map((part, index) => ({ text: part, noNewline: !ends && index === parts.length - 1 }));
}

function reconstruct(lines: readonly Line[], hunks: readonly DiffHunk[]): { before: Line[]; after: Line[] } {
  const before: Line[] = [];
  const after: Line[] = [];
  for (const hunk of hunks) {
    for (const item of hunk) {
      const entry: Line = { text: item.text, noNewline: Boolean(item.noNewline) };
      if (item.type === "context") {
        before.push(entry);
        after.push(entry);
      } else if (item.type === "del") {
        before.push(entry);
      } else {
        after.push(entry);
      }
    }
  }
  return { before, after };
}

/** Reference O(N*M) DP shortest edit distance (exact LCS oracle) for verifying optimality. */
function exactMinEditDistance(a: readonly Line[], b: readonly Line[]): number {
  const width = b.length + 1;
  const dp = new Uint32Array((a.length + 1) * width);
  for (let i = a.length - 1; i >= 0; i -= 1) {
    for (let j = b.length - 1; j >= 0; j -= 1) {
      dp[i * width + j] =
        a[i]!.text === b[j]!.text && a[i]!.noNewline === b[j]!.noNewline
          ? dp[(i + 1) * width + j + 1]! + 1
          : Math.max(dp[(i + 1) * width + j]!, dp[i * width + j + 1]!);
    }
  }
  return a.length + b.length - 2 * dp[0]!;
}

/** Deterministic PRNG (Mulberry32) so randomized equivalence tests are 100% reproducible. */
function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("artifacts lineDiff (linear-space Myers)", () => {
  test("matches exact LCS minimum edit distance and reconstructs both sides across 300 randomized cases", () => {
    const rand = mulberry32(0x5eed1234);
    const alphabet = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", ""];
    for (let trial = 0; trial < 300; trial += 1) {
      const lenA = Math.floor(rand() * 35);
      const lenB = Math.floor(rand() * 35);
      const aLines: string[] = [];
      const bLines: string[] = [];
      for (let i = 0; i < lenA; i += 1) aLines.push(alphabet[Math.floor(rand() * alphabet.length)]!);
      for (let j = 0; j < lenB; j += 1) bLines.push(alphabet[Math.floor(rand() * alphabet.length)]!);
      const aEnd = rand() < 0.7 ? "\n" : "";
      const bEnd = rand() < 0.7 ? "\n" : "";
      const before = aLines.length ? aLines.join("\n") + aEnd : "";
      const after = bLines.length ? bLines.join("\n") + bEnd : "";

      // Use context = Infinity so the single hunk contains the entire diff script for exact verification.
      const fullHunks = lineHunks(before, after, Number.POSITIVE_INFINITY);
      const aSplit = splitLines(before);
      const bSplit = splitLines(after);
      const expectedDist = exactMinEditDistance(aSplit, bSplit);

      if (expectedDist === 0) {
        expect(fullHunks).toEqual([]);
        continue;
      }
      expect(fullHunks).toHaveLength(1);
      const rebuilt = reconstruct(aSplit, fullHunks);
      expect(rebuilt.before).toEqual(aSplit);
      expect(rebuilt.after).toEqual(bSplit);

      const edits = fullHunks[0]!.filter((item) => item.type !== "context").length;
      expect(edits).toBe(expectedDist);
      // Standard unified diff order: no deletion immediately follows an addition without intervening context.
      for (let i = 1; i < fullHunks[0]!.length; i += 1) {
        expect(fullHunks[0]![i - 1]!.type === "add" && fullHunks[0]![i]!.type === "del").toBe(false);
      }
    }
  });

  test("handles empty inputs, identical files, pure inserts, pure deletes, and trailing newline changes", () => {
    expect(lineHunks("", "")).toEqual([]);
    expect(lineHunks("a\nb\n", "a\nb\n")).toEqual([]);
    expect(lineHunks("", "x\ny\n")).toEqual([
      [
        { type: "add", text: "x" },
        { type: "add", text: "y" },
      ],
    ]);
    expect(lineHunks("x\ny\n", "")).toEqual([
      [
        { type: "del", text: "x" },
        { type: "del", text: "y" },
      ],
    ]);
    expect(lineHunks("only", "only\n")).toEqual([
      [
        { type: "del", text: "only", noNewline: true },
        { type: "add", text: "only" },
      ],
    ]);
    expect(lineHunks("a\nb\n", "a\nb")).toEqual([
      [
        { type: "context", text: "a" },
        { type: "del", text: "b" },
        { type: "add", text: "b", noNewline: true },
      ],
    ]);
  });

  test("preserves minimal unified hunks on large >2,000-line files where quadratic LCS fell back", () => {
    const total = 4_000;
    const beforeLines = Array.from({ length: total }, (_, i) => `export const item_${i} = value(${i});`);
    const afterLines = [...beforeLines];
    // Edit near both ends so prefix/suffix trimming leaves ~3,980 middle lines (> 4M DP cells).
    afterLines[10] = "export const item_10 = updated(10);";
    afterLines[2_000] = "export const item_2000 = updated(2000);";
    afterLines[3_990] = "export const item_3990 = updated(3990);";

    const hunks = lineHunks(`${beforeLines.join("\n")}\n`, `${afterLines.join("\n")}\n`);
    expect(hunks).toHaveLength(3);
    for (const hunk of hunks) {
      const changed = hunk.filter((item) => item.type !== "context");
      expect(changed).toHaveLength(2);
      expect(changed[0]!.type).toBe("del");
      expect(changed[1]!.type).toBe("add");
    }
  });
});
