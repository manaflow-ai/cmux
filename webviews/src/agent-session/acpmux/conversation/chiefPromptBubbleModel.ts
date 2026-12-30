/// More than this many lines, or characters, and a Chief prompt opens collapsed.
const COLLAPSED_LINES = 6;
const COLLAPSED_CHARS = 600;

/// Whether a prompt is long enough to open collapsed.
export function isLongPrompt(text: string): boolean {
  if (text.length > COLLAPSED_CHARS) return true;
  let newlines = 0;
  let pos = 0;
  while (true) {
    const nl = text.indexOf("\n", pos);
    if (nl === -1) return false;
    newlines += 1;
    if (newlines >= COLLAPSED_LINES) return true;
    pos = nl + 1;
  }
}
