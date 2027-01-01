// Keys of the web terminal that Ghostty itself does not encode.

export interface KeyPress {
  key: string;
  ctrlKey: boolean;
  altKey: boolean;
  shiftKey: boolean;
  metaKey: boolean;
}

export function controlByte(letter: string): string | null {
  const code = letter.toUpperCase().charCodeAt(0);
  if (letter === " ") return "\0";
  return letter.length === 1 && code >= 0x40 && code <= 0x5f ? String.fromCharCode(code & 0x1f) : null;
}

/** What cmux on the Mac sends for keys that Ghostty leaves to the app, or null for all others. */
export function macKeyBytes(press: KeyPress): string | null {
  if (press.metaKey) return press.key === "Backspace" ? "\x15" : null;
  if (press.key === "Enter" && press.shiftKey) return "\x1b\r";
  return null;
}

/**
 * What a phone's text field holds between keys. Its keyboard reports a delete only when there is
 * something to delete, and often as an edit without a key press. Zero-width, so that two spaces
 * do not become a full stop.
 */
export const FIELD_PAD = "\u200b".repeat(8);

const deletes: Record<string, string> = {
  deleteContentBackward: "Backspace",
  deleteWordBackward: "\x17",
  deleteSoftLineBackward: "\x15",
  deleteHardLineBackward: "\x15",
};

/** What an edit of the text field means: a key to encode, or text to send. */
export function fieldEdit(value: string, inputType: string): { key: string } | { text: string } {
  const deleted = Object.hasOwn(deletes, inputType) ? deletes[inputType] : null;
  if (deleted === "Backspace") return { key: deleted };
  return { text: deleted ?? value.replaceAll("\u200b", "").replaceAll("\n", "\r") };
}
