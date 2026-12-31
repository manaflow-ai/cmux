import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { ChevronRight } from "./icons";
import { ChipDisclosureChevron } from "../chips/ChipDisclosureChevron";
import { copyTextResult } from "./clipboard";
import { COPIED_MS } from "./copyButtonModel";
import { useT } from "../i18n";

/// An error's own words, one click away (Lawrence, 2026-11-07: "we need better error messages in the
/// chat ui itself"): every error line in the chat says what happened in plain words and what to do,
/// and the agent's, acpmux's or the updater's raw text waits here, under Details, with Copy error
/// beside it for a bug report. Closed by default; the chat's chevron, never the browser's triangle.
/// The failed turn card, the start-failed card and the agent CLI line all draw it, so the three read
/// and copy the same way.
/// `chipChevron` draws the composer chips' chevron turned right (ComposerPickers.tsx ChevronIcon) in
/// place of the transcript's: New Tab's start failure sits over those chips, so its Details chevron
/// takes their size (2026-11-23: "make sure all of the icons are the same size").
export function ErrorDetails({
  text,
  className,
  chipChevron = false,
}: {
  text: string;
  className?: string;
  chipChevron?: boolean;
}) {
  const t = useT();
  const [open, setOpen] = useState(false);
  const [copiedFor, setCopiedFor] = useState<string | undefined>(undefined);
  const copied = copiedFor === text;
  const mounted = useRef(true);
  const request = useRef(0);
  const timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const stopVisibility = useRef<(() => void) | undefined>(undefined);
  const clearCopiedWatch = () => {
    if (timer.current !== undefined) {
      clearTimeout(timer.current);
      timer.current = undefined;
    }
    stopVisibility.current?.();
    stopVisibility.current = undefined;
  };
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      request.current += 1;
      clearCopiedWatch();
    };
  }, []);
  const [prevText, setPrevText] = useState(text);
  if (prevText !== text) {
    setPrevText(text);
    setCopiedFor((current) => (current === text ? current : undefined));
  }
  useLayoutEffect(() => {
    request.current += 1;
    clearCopiedWatch();
  }, [text]);
  return (
    <details
      className={className ? `cv-turn-error__details ${className}` : "cv-turn-error__details"}
      onToggle={(event) => setOpen(event.currentTarget.open)}
    >
      <summary className="cv-turn-note__summary">
        {t("turn.failure.details")}
        {chipChevron ? (
          <ChipDisclosureChevron className={`cv-rotor acpmux-chip-disclosure${open ? " is-open" : ""}`} />
        ) : (
          <ChevronRight size={12} aria-hidden="true" className={`cv-rotor${open ? " is-open" : ""}`} />
        )}
      </summary>
      <span className="cv-turn-error__raw">
        <span data-error-detail className="block font-mono text-detail whitespace-pre-wrap text-dim select-text">
          {text}
        </span>
        <button
          type="button"
          className="cv-turn-auth-action"
          onClick={() => {
            const target = text;
            const id = ++request.current;
            clearCopiedWatch();
            setCopiedFor(undefined);
            let reply: Promise<boolean>;
            try {
              reply = Promise.resolve(copyTextResult(target));
            } catch {
              reply = Promise.resolve(false);
            }
            void reply.then(
              (accepted) => {
                if (!mounted.current || request.current !== id) return;
                if (!accepted) {
                  setCopiedFor(undefined);
                  return;
                }
                setCopiedFor(target);
                const startNow = Date.now();
                const deadline = startNow + COPIED_MS;
                const arm = (now = Date.now()) => {
                  if (!mounted.current || request.current !== id) {
                    clearCopiedWatch();
                    return;
                  }
                  if (isPageHidden()) {
                    if (timer.current !== undefined) {
                      clearTimeout(timer.current);
                      timer.current = undefined;
                    }
                    return;
                  }
                  const remaining = deadline - now;
                  if (remaining <= 0) {
                    clearCopiedWatch();
                    setCopiedFor(undefined);
                    return;
                  }
                  if (timer.current !== undefined) clearTimeout(timer.current);
                  timer.current = setTimeout(() => {
                    clearCopiedWatch();
                    if (mounted.current && request.current === id) setCopiedFor(undefined);
                  }, remaining);
                };
                stopVisibility.current?.();
                stopVisibility.current = onPageVisibilityChange((hidden) => {
                  if (hidden) {
                    if (timer.current !== undefined) {
                      clearTimeout(timer.current);
                      timer.current = undefined;
                    }
                  } else {
                    arm();
                  }
                });
                arm(startNow);
              },
              () => {
                if (mounted.current && request.current === id) setCopiedFor(undefined);
              },
            );
          }}
        >
          {copied ? t("turn.copied") : t("turn.failure.copyError")}
        </button>
      </span>
    </details>
  );
}
