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
