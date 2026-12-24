// What a key press sends to the terminal, for the page's own text field (a phone's keyboard never
// reaches ghostty-web's key handler as whole keys).

export interface KeyPress {
  key: string;
  ctrlKey: boolean;
  altKey: boolean;
  shiftKey: boolean;
  metaKey: boolean;
}

const CURSOR: Record<string, string> = {
  ArrowUp: "A",
  ArrowDown: "B",
  ArrowRight: "C",
  ArrowLeft: "D",
  Home: "H",
  End: "F",
};
const PLAIN: Record<string, string> = {
  Enter: "\r",
  Backspace: "\x7f",
  Escape: "\x1b",
  Tab: "\t",
  Delete: "\x1b[3~",
  PageUp: "\x1b[5~",
  PageDown: "\x1b[6~",
};

export function controlByte(letter: string): string | null {
  const code = letter.toUpperCase().charCodeAt(0);
  if (letter === " ") return "\0";
  return letter.length === 1 && code >= 0x40 && code <= 0x5f ? String.fromCharCode(code & 0x1f) : null;
}

/** The bytes for a key, or null when the text field should take it as text. */
export function keyBytes(press: KeyPress, applicationCursor = false): string | null {
  if (press.metaKey) return press.key === "Backspace" ? "\x15" : null;
  const cursor = CURSOR[press.key];
  if (cursor) {
    const modifier = 1 + (press.shiftKey ? 1 : 0) + (press.altKey ? 2 : 0) + (press.ctrlKey ? 4 : 0);
    if (modifier > 1) return `\x1b[1;${modifier}${cursor}`;
    return `${applicationCursor ? "\x1bO" : "\x1b["}${cursor}`;
  }
  if (press.key === "Tab" && press.shiftKey) return "\x1b[Z";
  if (press.key === "Enter" && press.shiftKey) return "\x1b\r";
  const plain = PLAIN[press.key];
  if (plain) return press.altKey ? `\x1b${plain}` : plain;
  if (press.ctrlKey && press.key.length === 1) return controlByte(press.key);
  return null;
}

/** Answers ghostty-web writes for queries in the output (device attributes, colors, cursor place).
 * The Mac's own terminal already answers them, so a viewer must not send a second one. */
export function isTerminalReply(data: string): boolean {
  // oxlint-disable-next-line no-control-regex
  return /^\x1b(\[[?>=]?[\d;]*[cnRy]|\[[?][\d;]*u|\]|P|_)/.test(data) && data.length > 2;
}
