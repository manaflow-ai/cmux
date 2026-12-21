// Choose in Finder…: the native macOS open panel beside cmux's own folder and image picker. Leo,
// 2026-12-10: "for wallpaper selection potentially we want to go or be able to fall back to the
// actual findr that's native." The panel takes a folder (shuffled) or one picture or movie
// (`cmux.settings.backdrop.image.finder`). Three looks (FinderFallback.gallery.tsx):
// - button: a second subtle button after the cmux picker's own.
// - link: a quiet "or Choose in Finder…" line under it.
// - icon: a Finder icon button fused to the cmux picker's button.
// Shipped: button, because the fallback stays a full, labeled target next to the picker it falls
// back from (the link reads as fine print, the icon hides what it does behind a tooltip).
import type { ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { t } from "../strings";

export type FinderFallbackDesign = "button" | "link" | "icon";

/** The look that ships. */
export const FINDER_FALLBACK_DESIGN: FinderFallbackDesign = "button";

type Props = {
  /** The cmux picker's own button, which the fallback sits beside. */
  children: ReactNode;
  onChoose: () => unknown;
  disabled?: boolean;
  design?: FinderFallbackDesign;
};

/** A Finder glyph: a face split in two, as the Dock's. */
function FinderGlyph() {
  return (
    <svg
      width="14"
      height="14"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.3"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <rect x="2" y="2" width="12" height="12" rx="3" />
      <path d="M8.6 2v5.2H7.4V14" />
      <path d="M5 5.5v1M11 5.5v1M4.8 10.2c2 1.4 4.4 1.4 6.4 0" />
    </svg>
  );
}

export function FinderFallback({ children, onChoose, disabled, design = FINDER_FALLBACK_DESIGN }: Props) {
  const label = t("settingsWindow.backdropPicker.chooseInFinder");
  if (design === "link") {
    return (
      <span className="finder-fallback" data-finder-fallback="link">
        {children}
        <Button bare type="button" className="finder-fallback-link" disabled={disabled} onClick={() => void onChoose()}>
          {t("settingsWindow.backdropPicker.orChooseInFinder")}
        </Button>
      </span>
    );
  }
  if (design === "icon") {
    return (
      <span className="finder-fallback finder-fallback-fused" data-finder-fallback="icon">
        {children}
        <Tooltip label={label}>
          <Button
            type="button"
            variant="subtle"
            size="sm"
            icon
            className="finder-fallback-icon"
            aria-label={label}
            disabled={disabled}
            onClick={() => void onChoose()}
          >
            <FinderGlyph />
          </Button>
        </Tooltip>
      </span>
    );
  }
  return (
    <span className="finder-fallback" data-finder-fallback="button">
      {children}
      <Button type="button" variant="subtle" size="sm" disabled={disabled} onClick={() => void onChoose()}>
        <FinderGlyph />
        {label}
      </Button>
    </span>
  );
}
