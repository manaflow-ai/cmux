import React from "react";

export type ComposerExpandButtonProps = {
  /** Whether the composer is currently expanded to its taller editing cap. */
  expanded: boolean;
  /** Whether the button is visible (multi-line card mode). */
  visible: boolean;
  onToggle: () => void;
};

/**
 * Top-right expand (`⤢`) affordance for Variants B and C (`pill-morph`, `hero-dock`).
 * Fades and scales in smoothly when the composer morphs into multi-line card mode, letting the
 * reader toggle extra vertical editing height without shifting the text or toolbar.
 */
export function ComposerExpandButton({ expanded, visible, onToggle }: ComposerExpandButtonProps) {
  return (
    <button
      type="button"
      className="acpmux-composer-expand"
      data-visible={visible ? "true" : undefined}
      data-expanded={expanded ? "true" : undefined}
      aria-label={expanded ? "Collapse composer" : "Expand composer"}
      aria-pressed={expanded}
      tabIndex={visible ? 0 : -1}
      onMouseDown={(event) => event.preventDefault()}
      onClick={onToggle}
    >
      <svg
        className="acpmux-icon"
        viewBox="0 0 16 16"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        {expanded ? (
          <>
            <path d="M6.5 9.5 3 13m0 0h3m-3 0v-3" />
            <path d="M9.5 6.5 13 3m0 0h-3m3 0v3" />
          </>
        ) : (
          <>
            <path d="M9.5 6.5 13 3m0 0h-3m3 0v3" />
            <path d="M6.5 9.5 3 13m0 0h3m-3 0v-3" />
          </>
        )}
      </svg>
    </button>
  );
}
