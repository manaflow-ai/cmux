// The one-time "Welcome to cmux NEXT Cloud" glass dialog shown the first time a user selects Cloud
// while GitHub is not yet set up. Explains that Cloud runs on isolated machines without syncing the
// Mac's GitHub login or installing anything automatically, and routes directly to Settings -> Cloud
// (GitHub) or Settings -> Projects & Setup (Environments).
import { useRef } from "react";
import { Dialog, DialogDescription, DialogTitle } from "../../ui/Dialog";
import { DialogButton } from "../../ui/DialogButton";
import type { CloudWelcomeSettingsSection } from "./cloudWelcome";
import { GitHubMark } from "./conversation/icons";
import { useT } from "./i18n";
import { Icon } from "./icons/Icon";
import "./cloudWelcome.css";

export function CloudWelcomeDialog({
  open = true,
  onDismiss,
  onOpenSettings,
}: {
  open?: boolean;
  /** "Not now", Escape, or a click outside: closes and records `"closed"`. */
  onDismiss(): void;
  /** Closes, records `"used"`, and navigates straight to that Settings section. */
  onOpenSettings(section: CloudWelcomeSettingsSection): void;
}) {
  const t = useT();
  const openSettings = useRef<HTMLButtonElement | null>(null);
  return (
    <Dialog
      open={open}
      onOpenChange={(next) => {
        if (!next) onDismiss();
      }}
      initialFocus={openSettings}
      onKeyDown={(event) => {
        if (event.key !== "Enter" || (event.target as HTMLElement).closest("button")) return;
        event.preventDefault();
        onOpenSettings("cloud");
      }}
      className="ui-glass ui-glass-floats acpmux-cloud-welcome"
    >
      <div className="acpmux-cloud-welcome-header">
        <span className="acpmux-cloud-welcome-title-icon" aria-hidden="true">
          <Icon name="cloud" size={16} row />
        </span>
        <DialogTitle>{t("cloudWelcome.title")}</DialogTitle>
      </div>
      <DialogDescription>{t("cloudWelcome.body")}</DialogDescription>
      <div className="acpmux-cloud-welcome-rows">
        <button
          type="button"
          className="acpmux-cloud-welcome-row"
          onClick={() => onOpenSettings("cloud")}
          data-testid="cloud-welcome-github"
        >
          <span className="acpmux-cloud-welcome-row-icon" aria-hidden="true">
            <GitHubMark size={16} />
          </span>
          <span className="acpmux-cloud-welcome-row-copy">
            <span className="acpmux-cloud-welcome-row-title">{t("cloudWelcome.github.title")}</span>
            <span className="acpmux-cloud-welcome-row-body">{t("cloudWelcome.github.body")}</span>
          </span>
          <span className="acpmux-cloud-welcome-row-chevron" aria-hidden="true">
            <Icon name="disclosure.collapsed" size={12} row />
          </span>
        </button>
        <button
          type="button"
          className="acpmux-cloud-welcome-row"
          onClick={() => onOpenSettings("projects")}
          data-testid="cloud-welcome-environments"
        >
          <span className="acpmux-cloud-welcome-row-icon" aria-hidden="true">
            <Icon name="site.info" size={16} row />
          </span>
          <span className="acpmux-cloud-welcome-row-copy">
            <span className="acpmux-cloud-welcome-row-title">{t("cloudWelcome.environments.title")}</span>
            <span className="acpmux-cloud-welcome-row-body">{t("cloudWelcome.environments.body")}</span>
          </span>
          <span className="acpmux-cloud-welcome-row-chevron" aria-hidden="true">
            <Icon name="disclosure.collapsed" size={12} row />
          </span>
        </button>
      </div>
      <div className="acpmux-cloud-welcome-actions">
        <DialogButton
          dialogKey="escape"
          className="ui-button ui-btn"
          data-variant="subtle"
          data-size="md"
          onClick={onDismiss}
          data-testid="cloud-welcome-not-now"
        >
          {t("cloudWelcome.notNow")}
        </DialogButton>
        <DialogButton
          ref={openSettings}
          dialogKey="return"
          className="ui-button ui-btn"
          data-variant="solid"
          data-size="md"
          onClick={() => onOpenSettings("cloud")}
          data-testid="cloud-welcome-open-settings"
        >
          {t("cloudWelcome.openSettings")}
        </DialogButton>
      </div>
    </Dialog>
  );
}
