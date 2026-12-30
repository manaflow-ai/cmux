// Compact, calm Cloud v3 composer-hat status row.
// Renders `null` when healthy (WSS, transparent SSE fallback, and < 500 ms UFFD wakes) so Cloud
// Homes share the exact same composer hat with zero extra chrome during normal use.
import type { MouseEvent } from "react";
import { Button } from "../../../ui/Button";
import { cx } from "../../../ui/cx";
import { AlertCircle, Clock, Globe, Retry } from "../conversation/icons";
import { sanitizeCloudPortalUrl, type CloudHatRowKind, type CloudHatRowModel } from "./cloudHatModel";
import "./CloudHatRow.css";

export interface CloudHatRowProps {
  /** Derived status row from `deriveCloudHatRow` / `useCloudHatRow`, or `null` when healthy. */
  readonly row: CloudHatRowModel | null;
  /** Triggers an immediate captive-portal probe after external Wi-Fi sign-in (`captive_portal`). */
  readonly onRetry?: () => void;
  /** Reloads or reattaches on fencing-epoch conflict (`session_superseded`). Falls back to `onRetry`. */
  readonly onReload?: () => void;
  /** Optional native/host external opener for the sanitized captive-portal sign-in URL. */
  readonly onOpenPortalUrl?: (url: string) => void;
  readonly className?: string;
}

function StatusGlyph({ kind }: { readonly kind: CloudHatRowKind }) {
  switch (kind) {
    case "session_superseded":
    case "offline":
      return <AlertCircle size={14} />;
    case "captive_portal":
      return <Globe size={14} />;
    case "reconnecting":
      return <Retry size={14} />;
    case "waking":
    case "outbox_flushing":
      return <Clock size={14} />;
  }
}

export function CloudHatRow({ row, onRetry, onReload, onOpenPortalUrl, className }: CloudHatRowProps) {
  if (!row) return null;

  // Defense-in-depth: re-validate portal URL even if a caller built `CloudHatRowModel` directly.
  const safePortal = row.kind === "captive_portal" ? sanitizeCloudPortalUrl(row.portalUrl) : null;
  const actionHandler =
    row.actionKind === "reload" ? (onReload ?? onRetry) : row.actionKind === "retry" ? onRetry : undefined;
  const actionLabel = row.actionLabel ?? (row.actionKind === "reload" ? "Reattach" : null);

  const handlePortalClick = (event: MouseEvent<HTMLAnchorElement>) => {
    if (!safePortal || !onOpenPortalUrl) return;
    event.preventDefault();
    onOpenPortalUrl(safePortal.url);
  };

  return (
    <section
      className={cx("ui-glass ui-glass-floats acpmux-stack-material acpmux-cloud-hat", className)}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- explicit role="status" on composer hat section matching sibling hat bands.
      role="status"
      aria-live="polite"
      aria-atomic="true"
      data-kind={row.kind}
      data-tone={row.tone}
      data-logged-out={row.loggedOut ? "true" : "false"}
    >
      <span className="acpmux-cloud-hat__mark" aria-hidden="true">
        <StatusGlyph kind={row.kind} />
      </span>
      <div className="acpmux-cloud-hat__copy">
        <span className="acpmux-cloud-hat__label">{row.label}</span>
        {row.detail && <span className="acpmux-cloud-hat__detail">{row.detail}</span>}
      </div>
      {(safePortal || (actionHandler && actionLabel)) && (
        <div className="acpmux-cloud-hat__actions">
          {safePortal && (
            <a
              className="acpmux-cloud-hat__link"
              href={safePortal.url}
              target="_blank"
              rel="noopener noreferrer"
              onClick={handlePortalClick}
            >
              {`Sign in (${safePortal.host})`}
            </a>
          )}
          {actionHandler && actionLabel && (
            <Button variant="subtle" size="sm" className="acpmux-cloud-hat__action" onClick={actionHandler}>
              {actionLabel}
            </Button>
          )}
        </div>
      )}
    </section>
  );
}
