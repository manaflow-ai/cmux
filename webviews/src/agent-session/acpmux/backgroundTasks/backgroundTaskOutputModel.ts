// Pure formatting helpers for BackgroundTaskOutputView.tsx (kept in a .ts module for Fast Refresh).

/// Cap mounted output lines so even multi-megabyte logs stay responsive in O(1) DOM cost.
export const MAX_MOUNTED_OUTPUT_LINES = 1_500;

/// Splits stripped command output into display lines, keeping the true 1-based starting line number
/// when a very large output is windowed to its newest `MAX_MOUNTED_OUTPUT_LINES` lines.
export function splitOutputLines(output: string): { startLine: number; lines: string[]; omittedLines: number } {
  if (!output) return { startLine: 1, lines: [], omittedLines: 0 };
  const normalized = output.replace(/\r\n/g, "\n").replace(/\n$/, "");
  if (normalized.length === 0) return { startLine: 1, lines: [], omittedLines: 0 };
  const all = normalized.split("\n");
  if (all.length <= MAX_MOUNTED_OUTPUT_LINES) return { startLine: 1, lines: all, omittedLines: 0 };
  const omittedLines = all.length - MAX_MOUNTED_OUTPUT_LINES;
  return {
    startLine: omittedLines + 1,
    lines: all.slice(omittedLines),
    omittedLines,
  };
}
