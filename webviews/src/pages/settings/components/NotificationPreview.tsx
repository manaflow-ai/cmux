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

/**
 * Compact live preview at the top of Settings > Notifications showing how macOS banners,
 * message previews, notification sound, Dock unread badge, and workspace attention ring /
 * Needs You indicator combine in real time.
 */
export function NotificationPreview() {
  const desktop = useRowState("notifications.desktop").value ?? "unlessFocused";
  const dockBadge = useRowState("notifications.dockBadge").value !== false;
  const showPreviews = useRowState("notifications.showPreviews").value ?? "whenUnlocked";
  const sound = useRowState("notifications.sound").value ?? "default";
  const ring =
    typeof useRowState("notifications.attention.style").value === "string"
      ? (useRowState("notifications.attention.style").value as string)
      : "steady";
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
  const markLabel = mark === "glow" ? "Glow" : "Unread dot";
  const desktopLabel = typeof desktop === "string" ? (DESKTOP_LABELS[desktop] ?? "Unless focused") : "Unless focused";

  return (
    <div className="notif-preview-wrap" data-notification-preview="" aria-hidden="true">
      <div className="notif-preview-card">
        <div className="notif-banner" data-notif-banner="" data-off={bannersOff ? "" : undefined}>
          <span className="notif-app-icon">
            <Icon name="terminal" />
          </span>
          <div className="notif-banner-body">
            <div className="notif-banner-top">
              <span className="notif-banner-app">Claude · cmux-next</span>
              <span className="notif-banner-time">now</span>
            </div>
            <div className="notif-banner-text" data-notif-preview-text="">
              {previewText}
            </div>
            <div className="notif-banner-meta" data-notif-banner-meta="">
              <span>{desktopLabel}</span>
              <span>·</span>
              <span>{previewHint}</span>
              <span>·</span>
              <span>{soundLabel}</span>
            </div>
          </div>
        </div>

        <div className="notif-aside">
          <div className="notif-aside-row">
            <span className="notif-dock-tile" data-notif-dock="">
              <Icon name="terminal" />
              {dockBadge && (
                <span className="notif-dock-badge" data-notif-dock-badge="">
                  3
                </span>
              )}
            </span>
            <div className="notif-ws-pill" data-notif-ws-pill="" data-ring={ring} data-mark={mark}>
              <span className="notif-ws-name">cmux-next</span>
              {mark === "badge" && <span className="notif-ws-dot" data-notif-ws-dot="" />}
            </div>
          </div>
          <div className="notif-aside-caption" data-notif-aside-caption="">
            {dockBadge ? "Dock badge on" : "Dock badge off"} · {ringLabel} · {markLabel}
          </div>
        </div>
      </div>
    </div>
  );
}
