// The copy button in a code card's or tool output's corner, and under a prompt or a turn. It says
// "Copied", with a check, only when the clipboard took the text, and goes back to Copy after a
// moment. Its name is also its tooltip: a bare copy glyph does not say what it copies.
import { cornerAction } from "./cornerActions";
import { useEffect, useRef, useState } from "react";
import type { rovingTabStopProps } from "../../../ui/listRowKeyboard";
import { useT } from "../i18n";
import { copyTextResult } from "./clipboard";
import { Check, Copy } from "./icons";
import { COPIED_MS } from "./copyButtonModel";
async function runCopy(copy: (text: string) => Promise<boolean>, text: string): Promise<boolean> {
  try {
    return Boolean(await copy(text));
  } catch {
    return false;
  }
}

export function CopyButton({
  text,
  label,
  className = cornerAction(),
  copy = copyTextResult,
  size,
  copiedWord = false,
  ...tabStop
}: {
  text: string;
  label: string;
  className?: string;
  /** Puts `text` on the clipboard; a table's also adds its other formats (tableFormats.ts). */
  copy?: (text: string) => Promise<boolean>;
  /** The glyph's size; the icons' default when unset. */
  size?: number;
  /** Show the word "Copied" beside the check while it shows (a card corner's look, CardCopy.tsx). */
  copiedWord?: boolean;
} & Partial<ReturnType<typeof rovingTabStopProps>>) {
  const t = useT();
  const [copied, setCopied] = useState(false);
  const timer = useRef<number | undefined>(undefined);
  const mounted = useRef(true);
  const request = useRef(0);
  const prevText = useRef(text);
  // Most buttons never set a timer; a chat switch unmounts every mounted one at once.
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      request.current += 1;
      if (timer.current !== undefined) window.clearTimeout(timer.current);
      timer.current = undefined;
    };
  }, []);
  useEffect(() => {
    if (prevText.current === text) return;
    prevText.current = text;
    request.current += 1;
    if (timer.current !== undefined) window.clearTimeout(timer.current);
    timer.current = undefined;
    setCopied(false);
  }, [text]);
  const name = copied ? t("code.copied") : label;
  return (
    <button
      type="button"
      className={className}
      aria-label={name}
      // tooltip-allow: an icon button; the word "Copied" shows only after a copy, in the card corner's look.
      title={name}
      /* A transcript row's roving tab stop and its keys, from src/ui (rovingTabStopProps). */
      {...tabStop}
      data-copied={copied || undefined}
      onClick={async () => {
        const id = ++request.current;
        const done = await runCopy(copy, text);
        if (!mounted.current || request.current !== id) return;
        window.clearTimeout(timer.current);
        timer.current = undefined;
        setCopied(done);
        if (done) {
          const handle = window.setTimeout(() => {
            if (mounted.current && timer.current === handle) {
              timer.current = undefined;
              setCopied(false);
            }
          }, COPIED_MS);
          timer.current = handle;
        }
      }}
    >
      {copied ? <Check size={size} /> : <Copy size={size} />}
      {copied && copiedWord && <span className="cv-copy__word">{name}</span>}
    </button>
  );
}
