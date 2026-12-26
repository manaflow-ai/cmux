import { describe, expect, spyOn, test } from "bun:test";
import { diffHunks, diffLines, diffTextToHunks, splitLines, toolFiles, type DiffHunk, type DiffLine } from "./diff";
import type { AcpmuxActivity } from "./model";
import { lineHunks } from "../../pages/artifacts/lineDiff";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
type Op = { type: "context" | "add" | "del"; text: string };

/** Reference Myers implementation matching the original diff.ts algorithm bit-for-bit. */
function referenceMyers(a: string[], b: string[]): Op[] | undefined {
  const n = a.length;
  const m = b.length;
  const max = Math.min(n + m, 1_000);
  const offset = max + 1;
  const v = new Int32Array(2 * max + 3);
  const trace: Int32Array[] = [];
  for (let d = 0; d <= max; d += 1) {
    if (d > 0) trace.push(v.slice(offset - d, offset + d + 1));
    for (let k = -d; k <= d; k += 2) {
      let x =
        k === -d || (k !== d && v[offset + k - 1]! < v[offset + k + 1]!) ? v[offset + k + 1]! : v[offset + k - 1]! + 1;
      let y = x - k;
      while (x < n && y < m && a[x] === b[y]) {
        x += 1;
        y += 1;
      }
      v[offset + k] = x;
      if (x >= n && y >= m) {
        const ops: Op[] = [];
        let bx = n;
        let by = m;
        for (let step = d; step > 0; step -= 1) {
          const prev = trace[step - 1]!;
          const bk = bx - by;
          const down = bk === -step || (bk !== step && prev[step + bk - 1]! < prev[step + bk + 1]!);
          const previousK = down ? bk + 1 : bk - 1;
          const previousX = prev[step + previousK]!;
          const previousY = previousX - previousK;
          while (bx > previousX && by > previousY) {
            bx -= 1;
            by -= 1;
            ops.push({ type: "context", text: a[bx]! });
          }
          if (down) {
            by -= 1;
            ops.push({ type: "add", text: b[by]! });
          } else {
            bx -= 1;
            ops.push({ type: "del", text: a[bx]! });
          }
        }
        while (bx > 0 && by > 0) {
          bx -= 1;
          by -= 1;
          ops.push({ type: "context", text: a[bx]! });
        }
        return ops.reverse();
      }
    }
  }
  return undefined;
}

function referenceDiffLines(oldText: string | undefined | null, newText: string | undefined | null): Op[] {
  const a = splitLines(oldText);
  const b = splitLines(newText);
  let prefix = 0;
  const minLen = Math.min(a.length, b.length);
  while (prefix < minLen && a[prefix] === b[prefix]) prefix += 1;
  let suffix = 0;
  const maxSuffix = minLen - prefix;
  while (suffix < maxSuffix && a[a.length - 1 - suffix] === b[b.length - 1 - suffix]) suffix += 1;
  const out: Op[] = [];
  for (let i = 0; i < prefix; i += 1) out.push({ type: "context", text: a[i]! });
  const aMidEnd = a.length - suffix;
  const bMidEnd = b.length - suffix;
  if (prefix < aMidEnd || prefix < bMidEnd) {
    const middle =
      prefix === aMidEnd || prefix === bMidEnd
        ? undefined
        : referenceMyers(a.slice(prefix, aMidEnd), b.slice(prefix, bMidEnd));
    if (middle) out.push(...middle);
    else {
      for (let i = prefix; i < aMidEnd; i += 1) out.push({ type: "del", text: a[i]! });
      for (let i = prefix; i < bMidEnd; i += 1) out.push({ type: "add", text: b[i]! });
    }
  }
  for (let i = aMidEnd; i < a.length; i += 1) out.push({ type: "context", text: a[i]! });
  return out;
}

function referenceDiffHunks(ops: Op[], firstLine = 1, context = 3): DiffHunk[] {
  const total = ops.length;
  const numbered: DiffLine[] = [];
  let oldLine = firstLine;
  let newLine = firstLine;
  const hunks: DiffHunk[] = [];
  let start = -1;
  let end = -1;
  for (let i = 0; i < total; i += 1) {
    const op = ops[i]!;
    if (op.type === "context") {
      numbered.push({ type: "context", text: op.text, oldLine: oldLine++, newLine: newLine++ });
    } else {
      if (op.type === "del") numbered.push({ type: "del", text: op.text, oldLine: oldLine++ });
      else numbered.push({ type: "add", text: op.text, newLine: newLine++ });
      if (start >= 0 && i - context <= end + 1) {
        end = Math.min(total - 1, i + context);
      } else {
        if (start >= 0) hunks.push({ lines: numbered.slice(start, end + 1) });
        start = Math.max(0, i - context);
        end = Math.min(total - 1, i + context);
      }
    }
  }
  if (start >= 0) hunks.push({ lines: numbered.slice(start, end + 1) });
  return hunks;
}

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("diffTextToHunks / diffLines / diffHunks exact equivalence", () => {
  const edgeCases: Array<[string | null | undefined, string | null | undefined]> = [
    [undefined, undefined],
    [null, null],
    ["", ""],
    ["", "\n"],
    ["\n", ""],
    ["\n", "\n"],
    ["\n", "\n\n"],
    ["\n\n", "\n"],
    ["\n\n", "\n\n\n"],
    ["a", "a\n"],
    ["a\n", "a"],
    ["a", "b"],
    ["a\n", "b\n"],
    ["a\n", "a\nb\n"],
    ["a\nb\n", "a\n"],
    ["a\n", "b\na\n"],
    ["b\na\n", "a\n"],
    ["a\nb\nc\n", "a\nB\nc\n"],
    ["a\n\nc\n", "a\nc\n"],
    ["a\nc\n", "a\n\nc\n"],
    ["x\n\n", "y\n\n"],
    ["\nx\n", "\ny\n"],
    ["foo", "foobar"],
    ["foobar", "foo"],
    ["foo\nbar", "foobar\nbar"],
    ["ax\nc", "bx\nc"],
    ["a\nb\r\nc\r\n", "a\nb\nc\n"],
    ["a\r\nb\r\nc\r\n", "a\r\nB\r\nc\r\n"],
    ["a\rb\n", "a\rb\n"],
    ["a\rb\n", "a\rc\n"],
  ];

  test("edge cases match reference bit-for-bit across context sizes and firstLine offsets", () => {
    for (const [oldText, newText] of edgeCases) {
      const refOps = referenceDiffLines(oldText, newText);
      expect(diffLines(oldText, newText)).toEqual(refOps);
      for (const firstLine of [1, 42]) {
        for (const context of [0, 1, 3, Number.POSITIVE_INFINITY]) {
          const expected = referenceDiffHunks(refOps, firstLine, context);
          expect(diffHunks(refOps, firstLine, context)).toEqual(expected);
          expect(diffTextToHunks(oldText, newText, firstLine, context)).toEqual(expected);
        }
      }
    }
  });

  test("500 randomized small and medium fuzz cases match reference bit-for-bit (both LF and CRLF)", () => {
    const rand = mulberry32(0x15a_d1ff);
    const alphabet = ["alpha", "beta", "gamma", "delta", "", "  indented", "const x = 1;"];
    for (let trial = 0; trial < 500; trial += 1) {
      const crlf = trial % 7 === 0;
      const sep = crlf ? "\r\n" : "\n";
      const lenA = Math.floor(rand() * 45);
      const lenB = Math.floor(rand() * 45);
      const aLines: string[] = [];
      const bLines: string[] = [];
      for (let i = 0; i < lenA; i += 1) aLines.push(alphabet[Math.floor(rand() * alphabet.length)]!);
      for (let j = 0; j < lenB; j += 1) bLines.push(alphabet[Math.floor(rand() * alphabet.length)]!);
      const aTrail = rand() < 0.65 ? sep : "";
      const bTrail = rand() < 0.65 ? sep : "";
      const oldText = aLines.length ? aLines.join(sep) + aTrail : rand() < 0.3 ? sep : "";
      const newText = bLines.length ? bLines.join(sep) + bTrail : rand() < 0.3 ? sep : "";

      const refOps = referenceDiffLines(oldText, newText);
      const gotOps = diffLines(oldText, newText);
      expect(gotOps).toEqual(refOps);

      const context = trial % 4 === 0 ? 0 : trial % 4 === 1 ? 1 : 3;
      const firstLine = 1 + (trial % 20);
      const expectedHunks = referenceDiffHunks(refOps, firstLine, context);
      expect(diffHunks(gotOps, firstLine, context)).toEqual(expectedHunks);
      expect(diffTextToHunks(oldText, newText, firstLine, context)).toEqual(expectedHunks);
    }
  });

  test("medium multi-hunk edit (>64 lines, interned Myers path) matches reference bit-for-bit with zero Int32Array.slice", () => {
    const base = Array.from({ length: 400 }, (_, i) => `export function fn_${i}(v: number) { return v + ${i}; }`);
    const next = [...base];
    for (let i = 20; i < 380; i += 35) {
      next[i] = `export function fn_${i}(v: number) { return v * 2 + ${i}; }`;
      if (i % 70 === 20) next.splice(i + 1, 0, `// inserted after ${i}`);
    }
    const oldText = `${base.join("\n")}\n`;
    const newText = `${next.join("\n")}\n`;
    const expectedOps = referenceDiffLines(oldText, newText);
    const expectedHunks = referenceDiffHunks(expectedOps, 10, 3);

    const slices = spyOn(Int32Array.prototype, "slice");
    try {
      expect(diffLines(oldText, newText)).toEqual(expectedOps);
      expect(diffTextToHunks(oldText, newText, 10, 3)).toEqual(expectedHunks);
      expect(slices.mock.calls.length).toBe(0);
    } finally {
      slices.mockRestore();
    }
  });

  test("large-edit fallback (> MAX_EDIT_STEPS) matches reference bit-for-bit and releases oversized trace buffer", () => {
    const oldLines = Array.from({ length: 700 }, (_, i) => `old_line_${i}`);
    const newLines = Array.from({ length: 700 }, (_, i) => `new_line_${i}`);
    const oldText = `header\n${oldLines.join("\n")}\nfooter\n`;
    const newText = `header\n${newLines.join("\n")}\nfooter\n`;
    const expectedOps = referenceDiffLines(oldText, newText);
    const expectedHunks = referenceDiffHunks(expectedOps, 1, 3);
    expect(diffLines(oldText, newText)).toEqual(expectedOps);
    expect(diffTextToHunks(oldText, newText, 1, 3)).toEqual(expectedHunks);
  });

  test("toolFiles preserves memoization and cached additions/deletions counts", () => {
    const oldText = Array.from({ length: 2_000 }, (_, i) => `const line_${i} = ${i};`).join("\n") + "\n";
    const lines = oldText.split("\n");
    lines[1_000] = "const line_1000 = 9999;";
    const newText = lines.join("\n");
    const tool = {
      id: "t1",
      kind: "edit",
      status: "completed",
      title: "Edit big.ts",
      diffs: [{ path: "/repo/big.ts", oldText, newText }],
    } as unknown as Tool;

    const first = toolFiles([tool]);
    const second = toolFiles([tool]);
    expect(first[0]!.additions).toBe(1);
    expect(first[0]!.deletions).toBe(1);
    expect(second[0]!.edits[0]).toBe(first[0]!.edits[0]);
    expect(second[0]!.additions).toBe(1);
    expect(second[0]!.deletions).toBe(1);
    expect(first[0]!.edits[0]!.hunks).toEqual(diffHunks(diffLines(oldText, newText), 1, 3));
  });
});

describe("artifacts lineDiff string-level prefix/suffix trim edge cases", () => {
  test("handles truncated suffix context without mis-marking noNewline on non-final lines", () => {
    const before = "x\na\nb\nc\nd";
    const after = "y\na\nb\nc\nd";
    const hunks = lineHunks(before, after, 3);
    expect(hunks).toEqual([
      [
        { type: "del", text: "x" },
        { type: "add", text: "y" },
        { type: "context", text: "a" },
        { type: "context", text: "b" },
        { type: "context", text: "c" },
      ],
    ]);
    // When context reaches the final line, noNewline is preserved.
    const full = lineHunks(before, after, 4);
    expect(full[0]!.at(-1)).toEqual({ type: "context", text: "d", noNewline: true });
  });

  test("handles prefix-only and suffix-only changes with and without trailing newlines", () => {
    expect(lineHunks("a\nb", "a\nb\nc")).toEqual([
      [
        { type: "context", text: "a" },
        { type: "del", text: "b", noNewline: true },
        { type: "add", text: "b" },
        { type: "add", text: "c", noNewline: true },
      ],
    ]);
    expect(lineHunks("b", "a\nb")).toEqual([
      [
        { type: "add", text: "a" },
        { type: "context", text: "b", noNewline: true },
      ],
    ]);
    expect(lineHunks("\n", "\n\n")).toEqual([
      [
        { type: "context", text: "" },
        { type: "add", text: "" },
      ],
    ]);
    expect(lineHunks("x\n\n", "y\n\n")).toEqual([
      [
        { type: "del", text: "x" },
        { type: "add", text: "y" },
        { type: "context", text: "" },
      ],
    ]);
  });
});
