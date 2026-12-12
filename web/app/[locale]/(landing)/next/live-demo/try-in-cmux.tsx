"use client";

import { useEffect, useRef } from "react";
import { useTranslations } from "next-intl";
import { CMUX_NEXT_DOWNLOAD_PATH } from "@/app/lib/nightly-downloads";

function AppleGlyph() {
  return (
    <svg width="11" height="13" viewBox="0 0 14 17" fill="currentColor" aria-hidden="true">
      <path d="M11.6 9.03c-.02-1.9 1.55-2.82 1.62-2.86-.88-1.29-2.26-1.47-2.75-1.49-1.17-.12-2.28.69-2.88.69-.59 0-1.5-.67-2.47-.65-1.27.02-2.44.74-3.1 1.88-1.32 2.29-.34 5.68.95 7.54.63.91 1.38 1.93 2.36 1.9.95-.04 1.31-.61 2.46-.61 1.14 0 1.47.61 2.47.59 1.02-.02 1.67-.93 2.29-1.85.72-1.06 1.02-2.08 1.04-2.13-.02-.01-1.99-.77-2.01-3.03ZM9.71 3.45c.52-.63.87-1.51.78-2.39-.75.03-1.66.5-2.2 1.13-.48.56-.9 1.45-.79 2.31.84.07 1.69-.42 2.21-1.05Z" />
    </svg>
  );
}

/**
 * What the preview window shows when a visitor does something only the real
 * app can (sends their own prompt, opens a site that is not in the demo):
 * a short line and a Download for Mac button. `placement` picks where it sits
 * in its positioned parent: above a composer, or centered on a page.
 */
export function TryInCmuxCard({
  title,
  detail,
  placement = "above-composer",
  onDismiss,
}: {
  title?: string;
  detail?: string;
  placement?: "above-composer" | "pane-bottom" | "center";
  onDismiss?: () => void;
}) {
  const t = useTranslations("next.tryInCmux");
  const heading = title ?? t("title");
  const cardRef = useRef<HTMLDivElement>(null);
  // The control that had focus when the card appeared (the composer a visitor typed in): a
  // dismissal that removes a focused card button hands focus back there.
  const openerRef = useRef<Element | null>(null);
  useEffect(() => {
    openerRef.current = document.activeElement;
  }, []);
  const dismiss = () => {
    if (!onDismiss) return;
    const hadFocus = cardRef.current?.contains(document.activeElement) ?? false;
    onDismiss();
    const opener = openerRef.current;
    if (hadFocus && opener instanceof HTMLElement && opener.isConnected) opener.focus();
  };

  // Click elsewhere or Escape to dismiss, like the app's popovers.
  useEffect(() => {
    if (!onDismiss) return;
    const onDown = (e: PointerEvent) => {
      if (cardRef.current && !cardRef.current.contains(e.target as Node)) onDismiss();
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onDismiss();
    };
    // Wait a frame so the click that opened the card does not close it.
    const raf = requestAnimationFrame(() => document.addEventListener("pointerdown", onDown));
    window.addEventListener("keydown", onKey);
    return () => {
      cancelAnimationFrame(raf);
      document.removeEventListener("pointerdown", onDown);
      window.removeEventListener("keydown", onKey);
    };
  }, [onDismiss]);

  return (
    <div
      ref={cardRef}
      className={`cm-try-card is-${placement}`}
      // A non-modal note beside the preview, not a dialog: it never takes focus or traps it.
      role="region"
      aria-label={heading}
      onPointerDown={(e) => e.stopPropagation()}
    >
      <div className="cm-try-text">
        <span className="cm-try-title">{heading}</span>
        {detail && <span className="cm-try-detail">{detail}</span>}
      </div>
      <div className="cm-try-actions">
        <a className="cm-try-download" href={CMUX_NEXT_DOWNLOAD_PATH}>
          <AppleGlyph />
          {t("download")}
        </a>
        {onDismiss && (
          <button type="button" className="cm-try-dismiss" onClick={dismiss}>
            {t("notNow")}
          </button>
        )}
      </div>
    </div>
  );
}
