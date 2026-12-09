import { useEffect, useRef } from "react";
import { Button } from "../../../ui/Button";
import { focusRoute } from "../../../ui/focusRoute";
import type { SchemaRow } from "../schema";
import { t, text } from "../strings";

/**
 * Toggles that send something off the person's machines: the page shows the row's `help` (its consent
 * text, from schemas/settings/source) with Turn On and Cancel before it writes `true`. Turning one off
 * never asks. `diagnostics.shareInstallCounts` is the person's install counts choice, which the platform
 * reports to their Cloud machines as `usage_sharing` (cmuxterm-hq plans/cloud/images-per-user.md).
 * `app.sendAnonymousTelemetry` is the person's opt-in for crash reports and anonymous analytics (off by
 * default).
 */
export const CONSENT_ROWS: ReadonlySet<string> = new Set([
  "diagnostics.shareInstallCounts",
  "app.sendAnonymousTelemetry",
]);

export function asksConsent(row: SchemaRow): boolean {
  return row.kind === "toggle" && CONSENT_ROWS.has(row.key) && text(row.help) !== "";
}

/** The consent text under the row, with Turn On (writes true) and Cancel (writes nothing). */
export function ConsentPrompt({
  row,
  labelId,
  onAccept,
  onCancel,
}: {
  row: SchemaRow;
  labelId: string;
  onAccept(): void;
  onCancel(): void;
}) {
  const acceptRef = useRef<HTMLButtonElement | null>(null);
  useEffect(() => {
    focusRoute(acceptRef.current, "person", "settings consent prompt opened", { preventScroll: true });
  }, []);
  return (
    <div className="accounts-body">
      <div
        className="accounts-form"
        role="alertdialog"
        aria-labelledby={labelId}
        data-consent-prompt={row.key}
        tabIndex={-1}
        onKeyDown={(event) => {
          if (event.defaultPrevented || event.repeat || event.nativeEvent.isComposing) return;
          if (event.key === "Escape") {
            event.preventDefault();
            onCancel();
            return;
          }
          if (
            event.key === "Enter" &&
            !event.metaKey &&
            !event.ctrlKey &&
            !event.altKey &&
            !event.shiftKey &&
            !(event.target instanceof Element && event.target.closest("button, a[href]"))
          ) {
            event.preventDefault();
            onAccept();
          }
        }}
      >
        <span className="row-help">{text(row.help)}</span>
        <div className="accounts-buttons">
          <Button
            ref={acceptRef}
            type="button"
            className="button"
            aria-keyshortcuts="Enter"
            data-consent-action="accept"
            onClick={onAccept}
          >
            {t("settingsWindow.cloud.turnOn")}
          </Button>
          <Button type="button" className="button" data-consent-action="cancel" onClick={onCancel}>
            {t("settingsWindow.cancel")}
          </Button>
        </div>
      </div>
    </div>
  );
}
