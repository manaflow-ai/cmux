import React from "react";
import { openAddAccount, openPicker } from "./pickerOpeners";
import { useT } from "./i18n";
import { Button } from "../../ui/Button";

export type UnsignedTopStripProps = {
  /// Bold lead sentence, e.g. "No Claude account connected."
  lead?: string;
  /// Supporting muted text, e.g. "Add an account to send messages."
  detail: string;
  /// Primary action button text (defaults to "Add account").
  actionLabel?: string;
  /// Fallback when the model picker's inline Add Account view cannot open.
  onFallbackAction?(): void;
  /// When true, prefer `onFallbackAction` over inline Add Account (e.g. cmux sign-in or Replace key).
  preferFallback?: boolean;
  className?: string;
};

/// Fused 1-line unsigned account strip inside the top of the composer card
/// (Unsigned Account Prompt lab: `attached-top-bar`).
export function UnsignedTopStrip({
  lead,
  detail,
  actionLabel,
  onFallbackAction,
  preferFallback = false,
  className,
}: UnsignedTopStripProps) {
  const t = useT();
  const label = actionLabel ?? t("picker.addAccount");
  return (
    <div
      className={
        className
          ? `acpmux-composer-remote-note acpmux-unsigned-top-strip ${className}`
          : "acpmux-composer-remote-note acpmux-unsigned-top-strip"
      }
      role="alert"
    >
      <div className="acpmux-unsigned-top-strip-left">
        <span className="acpmux-unsigned-top-strip-icon" aria-hidden="true">
          <svg
            width="14"
            height="14"
            viewBox="0 0 14 14"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.35"
            strokeLinecap="round"
          >
            <circle cx="7" cy="7" r="5.5" />
            <path d="M7 4.2v3.3" />
            <circle cx="7" cy="9.9" r="0.65" fill="currentColor" stroke="none" />
          </svg>
        </span>
        <span className="acpmux-unsigned-top-strip-copy">
          {lead ? (
            <>
              <strong>{lead}</strong> {detail}
            </>
          ) : (
            detail
          )}
        </span>
      </div>
      <div className="acpmux-unsigned-top-strip-actions">
        <Button
          bare
          type="button"
          className="acpmux-unsigned-strip-ghost"
          onPointerDown={(event) => {
            event.stopPropagation();
          }}
          onMouseDown={(event) => {
            event.stopPropagation();
          }}
          onClick={() => {
            openPicker(t("picker.model"));
          }}
        >
          Switch model
        </Button>
        <Button
          bare
          type="button"
          className="acpmux-unsigned-strip-primary"
          onPointerDown={(event) => {
            event.stopPropagation();
          }}
          onMouseDown={(event) => {
            event.stopPropagation();
          }}
          onClick={() => {
            if (preferFallback && onFallbackAction) {
              onFallbackAction();
              return;
            }
            if (!openAddAccount()) onFallbackAction?.();
          }}
        >
          {label}
        </Button>
      </div>
    </div>
  );
}
