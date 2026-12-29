import { useLayoutEffect, useMemo, useState } from "react";

class RevealFlagHolder {
  reveal: number;
  value: boolean;

  constructor(reveal: number, value: boolean) {
    this.reveal = reveal;
    this.value = value;
  }

  commit(reveal: number, value: boolean): void {
    this.reveal = reveal;
    this.value = value;
  }

  set(next: boolean | ((previous: boolean) => boolean)): boolean {
    const resolved = typeof next === "function" ? next(this.value) : next;
    if (resolved === this.value) return false;
    this.value = resolved;
    return true;
  }
}

/// A boolean disclosure flag that snaps to `onReveal` synchronously on Pass 1 whenever `reveal`
/// changes to a positive Find-in-Chat count, while remaining user-toggleable with zero
/// render-phase `setState` retries.
export function useRevealFlag(reveal: number, onReveal: boolean, initial: boolean) {
  const [holder] = useState(() => new RevealFlagHolder(reveal, initial));
  const [, setVersion] = useState(0);
  const value = reveal !== holder.reveal && reveal > 0 ? onReveal : holder.value;
  useLayoutEffect(() => {
    holder.commit(reveal, value);
  }, [holder, reveal, value]);
  const setValue = (next: boolean | ((previous: boolean) => boolean)) => {
    if (holder.set(next)) setVersion((version) => version + 1);
  };
  return [value, setValue] as const;
}

/// Terminal control codes: CSI sequences (colours, `\x1b[?25l`, `\x1b[2~`, `\x1b[0 q`), OSC
/// strings such as hyperlinks (`\x1b]8;;URL\x07text\x1b]8;;\x07`), charset picks (`tput sgr0`
/// writes `\x1b(B`) and the two-byte keypad and cursor-save codes. Each starts with ESC, so no
/// plain text is taken.
// eslint-disable-next-line no-control-regex
const ANSI = /\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()*+][0-9A-Za-z]|\x1b[=>78DEHM]/g;

export const stripAnsi = (text: string) => (text.includes("\x1b") ? text.replace(ANSI, "") : text);

/// The end a long output shows: its last lines, and no more than this many characters of them.
const TAIL_LINES = 400;
const TAIL_CHARS = 40_000;

/// The end of `text` a closed-up output shows, or undefined when all of it fits.
export function outputTail(text: string): string | undefined {
  // The line break before the last TAIL_LINES lines, when there are more; a final newline ends
  // the last line rather than starting another.
  let at = text.endsWith("\n") ? text.length - 1 : text.length;
  for (let n = 0; n < TAIL_LINES && at > 0; n++) at = text.lastIndexOf("\n", at - 1);
  let start = Math.max(at > 0 ? at + 1 : 0, text.length - TAIL_CHARS);
  // A cut inside one long line must not split a surrogate pair.
  if (start > 0) {
    const code = text.charCodeAt(start);
    if (code >= 0xdc00 && code <= 0xdfff) start++;
  }
  return start > 0 ? text.slice(start) : undefined;
}

/// What an opened call shows of `output` (colour codes removed): its end while long, all of it
/// once the reader asks. Each new `reveal` (Find in Chat revealed the call, and a match may be in
/// the head) shows all of it too; the reader can still close it up.
export function useOutput(output: string | undefined, reveal = 0) {
  const [all, setAll] = useRevealFlag(reveal, true, reveal > 0);
  const [text, tail] = useMemo(() => {
    const text = output === undefined ? undefined : stripAnsi(output);
    return [text, text === undefined ? undefined : outputTail(text)] as const;
  }, [output]);
  return {
    text,
    tail,
    shown: all || tail === undefined ? text : tail,
    cut: !all && tail !== undefined,
    long: tail !== undefined,
    all,
    toggle: () => setAll((value) => !value),
  };
}
