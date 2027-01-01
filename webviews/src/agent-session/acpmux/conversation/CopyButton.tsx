// The copy button in a code card's or tool output's corner, and under a prompt or a turn. It says
// "Copied", with a check, only when the clipboard took the text, and goes back to Copy after a
// moment. Its name is also its tooltip: a bare copy glyph does not say what it copies.
import { cornerAction } from "./cornerActions";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { rovingTabStopProps } from "../../../ui/listRowKeyboard";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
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
  const [prevTextState, setPrevTextState] = useState(text);
  if (prevTextState !== text) {
    setPrevTextState(text);
    setCopied(false);
  }
  const resetCleanup = useRef<(() => void) | undefined>(undefined);
  const mounted = useRef(true);
  const request = useRef(0);
  const prevText = useRef(text);
  // Most buttons never set a timer; a chat switch unmounts every mounted one at once.
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      request.current += 1;
      resetCleanup.current?.();
      resetCleanup.current = undefined;
    };
  }, []);
  useLayoutEffect(() => {
    if (prevText.current === text) return;
    prevText.current = text;
    request.current += 1;
    resetCleanup.current?.();
    resetCleanup.current = undefined;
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
        resetCleanup.current?.();
        resetCleanup.current = undefined;
        setCopied(done);
        if (done) {
          const start = Date.now();
          const dueAt = start + COPIED_MS;
          let timer: number | undefined;
          let unsubscribe: (() => void) | undefined;
          let finished = false;
          const clear = () => {
            if (timer !== undefined) {
              window.clearTimeout(timer);
              timer = undefined;
            }
          };
          const detach = () => {
            if (unsubscribe !== undefined) {
              const stop = unsubscribe;
              unsubscribe = undefined;
              stop();
            }
          };
          const finish = () => {
            if (finished) return;
            finished = true;
            clear();
            detach();
            const active = resetCleanup.current === cleanup;
            if (active) resetCleanup.current = undefined;
            if (mounted.current && active) setCopied(false);
          };
          const arm = (now: number) => {
            if (finished || timer !== undefined) return;
            const left = dueAt - now;
            if (left <= 0) {
              finish();
              return;
            }
            // timeout: reset Copied state back to Copy; hibernates while hidden.
            timer = window.setTimeout(() => {
              timer = undefined;
              finish();
            }, left);
          };
          const cleanup = () => {
            finished = true;
            clear();
            detach();
          };
          resetCleanup.current = cleanup;
          if (!isPageHidden()) arm(start);
          if (!finished) {
            unsubscribe = onPageVisibilityChange((hidden) => {
              if (finished) return;
              if (hidden) clear();
              else arm(Date.now());
            });
          }
        }
      }}
    >
      {copied ? <Check size={size} /> : <Copy size={size} />}
      {copied && copiedWord && <span className="cv-copy__word">{name}</span>}
    </button>
  );
}
