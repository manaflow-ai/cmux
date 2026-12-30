// Pure formatting helpers for BackgroundTaskOutputView.tsx (kept in a .ts module for Fast Refresh).

/// Cap mounted output lines so even multi-megabyte logs stay responsive in O(1) DOM cost.
export const MAX_MOUNTED_OUTPUT_LINES = 1_500;

/// Splits stripped command output into display lines, keeping the true 1-based starting line number
/// when a very large output is windowed to its newest `MAX_MOUNTED_OUTPUT_LINES` lines.
export function splitOutputLines(output: string): { startLine: number; lines: string[]; omittedLines: number } {
  if (!output) return { startLine: 1, lines: [], omittedLines: 0 };
  let end = output.length;
  if (output.charCodeAt(end - 1) === 10) {
    end -= end > 1 && output.charCodeAt(end - 2) === 13 ? 2 : 1;
  }
  if (end === 0) return { startLine: 1, lines: [], omittedLines: 0 };

  let totalLines = 1;
  let pos = 0;
  while (true) {
    const nl = output.indexOf("\n", pos);
    if (nl === -1 || nl >= end) break;
    totalLines += 1;
    pos = nl + 1;
  }

  const omittedLines = totalLines > MAX_MOUNTED_OUTPUT_LINES ? totalLines - MAX_MOUNTED_OUTPUT_LINES : 0;
  let cursor = 0;
  for (let skipped = 0; skipped < omittedLines; skipped += 1) {
    cursor = output.indexOf("\n", cursor) + 1;
  }

  const count = totalLines - omittedLines;
  const lines: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const nl = i + 1 < count ? output.indexOf("\n", cursor) : end;
    const lineEnd = nl < end && nl > cursor && output.charCodeAt(nl - 1) === 13 ? nl - 1 : nl;
    lines.push(output.slice(cursor, lineEnd));
    cursor = nl + 1;
  }
  return { startLine: omittedLines + 1, lines, omittedLines };
}
