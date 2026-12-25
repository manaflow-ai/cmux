// Every open-ended loop in the transcript row model and its live update path says why it ends.
//
// `direct.ts` shipped a `while (lo < hi)` whose fallback set `hi = lo` — a no-op when `mid === lo` —
// and `compactHistoryWindow` shipped a cursor that jumped back to a skipped block when a turn kept
// growing. Both spun Leo's renderer at 100% CPU until the pane was closed. A counted `for` loop
// (`for (let i = 0; i < n; i++)`) carries its bound in its header; a `while`, `do ... while`, or
// condition-less `for` does not, so it needs a `// ends: <reason>` line above it naming the cursor
// that moves, the break, or the cap.
//
// `test/check-cursor-loops.test.ts` runs this; `bun scripts/check-cursor-loops.ts` runs it alone.
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { createLineIndex, forEachOxcChild, parseOxc, type Comment, type LineIndex, type OxcNode } from "./oxcAstWalk";

const SRC = join(dirname(fileURLToPath(import.meta.url)), "../src");
const ACPMUX = "agent-session/acpmux";
/// The files the rule reads, under src/: single files, and directories read whole.
export const LOOP_FILES = [
  `${ACPMUX}/direct.ts`,
  `${ACPMUX}/placedHeightIndex.ts`,
  `${ACPMUX}/tailCache.ts`,
  `${ACPMUX}/conversation/turns.ts`,
];
export const LOOP_DIRS = [`${ACPMUX}/rows`];

/// A `//` or `///` comment that says why its loop ends.
const MARKER = /^\/\/\/?\s*ends:\s*\S/;

export type LoopFinding = { file: string; line: number; text: string };

/// A loop the rule reads, from the parsed source: a `while`, a `do ... while` (once, at its `do`) and a `for` with no
/// condition. A `while (` in a string, a template literal or a comment is no node, and a header split over lines is one.
function isCursorLoop(node: OxcNode): boolean {
  return (
    node.type === "WhileStatement" || node.type === "DoWhileStatement" || (node.type === "ForStatement" && !node.test)
  );
}

type LineComment = { start: number; text: string };

/// The `//` comments of a source by the 0-based line each starts on.
function lineComments(comments: Comment[], text: string, lineIndex: LineIndex): Map<number, LineComment[]> {
  const byLine = new Map<number, LineComment[]>();
  for (const comment of comments) {
    if (comment.type !== "Line") continue;
    const line = lineIndex.lineOf(comment.start);
    const list = byLine.get(line) ?? [];
    list.push({ start: comment.start, text: text.slice(comment.start, comment.end) });
    byLine.set(line, list);
  }
  return byLine;
}

/// The loops in one file's text that do not say why they end.
export function findUnprovedLoops(file: string, text: string): LoopFinding[] {
  const parsed = parseOxc(file, text, file.endsWith(".tsx") ? "tsx" : "ts");
  const lineIndex = createLineIndex(text);
  const lines = text.split("\n");
  const comments = lineComments(parsed.comments, text, lineIndex);
  const marked = (line: number) => (comments.get(line) ?? []).some((comment) => MARKER.test(comment.text));
  /// A line that holds only a `//` comment: its first non-blank character starts one.
  const commentOnly = (line: number) => {
    const raw = lines[line]!;
    const first = lineIndex.lineStart(line) + raw.length - raw.trimStart().length;
    return (comments.get(line) ?? []).some((comment) => comment.start === first);
  };
  const findings: LoopFinding[] = [];
  const visit = (node: OxcNode) => {
    if (isCursorLoop(node)) {
      const line = lineIndex.lineOf(node.start);
      let proved = marked(line);
      // ends: `above` falls by one each pass, to 0 at most
      for (let above = line - 1; !proved && above >= 0 && commentOnly(above); above -= 1) proved = marked(above);
      if (!proved) findings.push({ file, line: line + 1, text: lines[line]!.trim() });
    }
    forEachOxcChild(node, visit);
  };
  visit(parsed.program as unknown as OxcNode);
  return findings;
}

function sourceFiles(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return sourceFiles(path);
    return /\.tsx?$/.test(entry.name) && !/\.test\.tsx?$/.test(entry.name) ? [path] : [];
  });
}

/// Every loop in the rule's files that does not say why it ends.
export function findAllUnprovedLoops(srcDir: string = SRC): LoopFinding[] {
  const paths = [
    ...LOOP_FILES.map((file) => join(srcDir, file)),
    ...LOOP_DIRS.flatMap((dir) => sourceFiles(join(srcDir, dir))),
  ];
  return paths.flatMap((path) => findUnprovedLoops(relative(srcDir, path), readFileSync(path, "utf8")));
}

if (import.meta.main) {
  const found = findAllUnprovedLoops();
  for (const f of found)
    console.error(
      `cursor loop: ${f.file}:${f.line}: ${f.text} ` +
        "(say why it ends in a `// ends: <reason>` line above it: the cursor that moves each pass, a check that " +
        "returns when a pass moved nothing, or a cap)",
    );
  if (found.length) process.exitCode = 1;
  else console.log("Cursor loops checked: each says why it ends.");
}
