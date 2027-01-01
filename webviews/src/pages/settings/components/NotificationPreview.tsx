import type { CSSProperties } from "react";
import { STATUS_UNREAD } from "../../../theme/statusColors";
import { useRowState } from "../context";
import { Icon } from "../icons";
import "../notificationPreview.css";

const RING_LABELS: Readonly<Record<string, string>> = {
  steady: "Steady ring",
  pulse: "Pulsing ring",
  blink: "Blinking ring",
  none: "No ring",
};

const DESKTOP_LABELS: Readonly<Record<string, string>> = {
  unlessFocused: "Unless focused",
  always: "Always show",
  whenInactive: "When inactive",
  never: "Banners off",
};

const HEX_COLOR_RE = /^#?([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/;

function normalizeHexColor(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  const match = HEX_COLOR_RE.exec(trimmed);
  return match ? `#${match[1]!.toUpperCase()}` : null;
}

/**
 * Compact live preview at the top of Settings > Notifications showing an authentic macOS
 * notification banner, quiet delivery chips, an authentic cmux sidebar workspace row whose colors
 * match real cmux rendering (`notifications.attention.color` when set, else `Palette.accentFill` /
 * `--ds-color-accent` per `AttentionHighlightLook.swift`, and `--cmux-status-unread` /
 * `STATUS_UNREAD` `#3982f5` per `Palette.notificationBlue` and `WorkspaceRowView+NeedsYouGlow`),
 * plus a live Dock unread badge.
 */
export function NotificationPreview() {
  const desktop = useRowState("notifications.desktop").value ?? "unlessFocused";
  const dockBadge = useRowState("notifications.dockBadge").value !== false;
  const showPreviews = useRowState("notifications.showPreviews").value ?? "whenUnlocked";
  const sound = useRowState("notifications.sound").value ?? "default";
  const styleVal = useRowState("notifications.attention.style").value;
  const ring = typeof styleVal === "string" ? styleVal : "steady";
  const customRingColor = normalizeHexColor(useRowState("notifications.attention.color").value);
  const mark = useRowState("notifications.attention.mark").value === "glow" ? "glow" : "badge";

  const bannersOff = desktop === "never";
  const previewText =
    showPreviews === "never" ? "New notification" : "Finished refactoring settings — ready for review.";
  const previewHint =
    showPreviews === "whenUnlocked"
      ? "Hidden while locked"
      : showPreviews === "never"
        ? "Preview hidden"
        : "Full preview";
  const soundLabel = sound === "none" ? "Sound muted" : "Sound on";
  const ringLabel = RING_LABELS[ring] ?? "Steady ring";
  const markLabel = mark === "glow" ? "Blue glow" : "Unread dot";
  const desktopLabel = typeof desktop === "string" ? (DESKTOP_LABELS[desktop] ?? "Unless focused") : "Unless focused";

  const rowColorVars = {
    "--notif-unread-color": `var(--cmux-status-unread, ${STATUS_UNREAD})`,
    ...(customRingColor ? { "--notif-ring-color": customRingColor } : {}),
  } as CSSProperties;

  return (
    <div className="notif-preview-wrap" data-notification-preview="" aria-hidden="true">
      <div className="notif-preview-card">
        <div className="notif-banner-col">
          <div className="notif-banner" data-notif-banner="" data-off={bannersOff ? "" : undefined}>
            <span className="notif-app-icon">
              <Icon name="terminal" />
            </span>
            <div className="notif-banner-body">
              <div className="notif-banner-top">
                <span className="notif-banner-title">cmux</span>
                <span className="notif-banner-time">now</span>
              </div>
              <div className="notif-banner-sub">Claude · cmux-next</div>
              <div className="notif-banner-text" data-notif-preview-text="">
                {previewText}
              </div>
            </div>
          </div>

          <div className="notif-chips" data-notif-banner-meta="">
            <span className="notif-chip">{desktopLabel}</span>
            <span className="notif-chip">{previewHint}</span>
            <span className="notif-chip">{soundLabel}</span>
          </div>
        </div>

        <div className="notif-aside">
          <div className="notif-rail">
            <div className="notif-rail-head">Workspaces</div>
            <div
              className="notif-ws-row"
              data-notif-ws-pill=""
              data-ring={ring}
              data-mark={mark}
              data-ring-color={customRingColor ?? "theme-accent"}
              style={rowColorVars}
            >
              <div className="notif-ws-top">
                <span className="notif-ws-name">cmux-next</span>
                {mark === "badge" && <span className="notif-ws-dot" data-notif-ws-dot="" />}
              </div>
              <div className="notif-ws-meta">
                <Icon name="folder" />
                <span>~/Projects/cmux</span>
              </div>
            </div>
          </div>

          <div className="notif-dock-strip">
            <span className="notif-dock-tile" data-notif-dock="">
              <Icon name="terminal" />
              {dockBadge && (
                <span className="notif-dock-badge" data-notif-dock-badge="">
                  3
                </span>
              )}
            </span>
            <span className="notif-aside-caption" data-notif-aside-caption="">
              {dockBadge ? "Dock badge" : "No Dock badge"} · {ringLabel} · {customRingColor ?? markLabel}
            </span>
          </div>
        </div>
      </div>
    </div>
  );
}
