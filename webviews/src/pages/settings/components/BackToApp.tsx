import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import { Icon } from "../icons";
import { t } from "../strings";

/**
 * Back to App, the first row of the sections while Settings has the app sidebar
 * (`window.settingsPresentation` "sidebar", #74454 prototype, as Capy draws its settings). The host
 * marks that time on `<html>` (`data-settings-sidebar="taken"`, WindowController.applySettingsSidebar);
 * otherwise appSidebar.css hides the row, so a Settings tab or Full Window page shows none. A click leaves
 * Settings for what the window showed before (`cmux.settings.leave`).
 */
export function BackToApp() {
  const store = useStore();
  return (
    <Button bare className="section-link sidebar-back" data-sidebar-back="" onClick={() => store.leave()}>
      <span className="section-link-content">
        <span className="section-icon">
          <Icon name="chevron.backward" />
        </span>
        <span className="section-name">{t("settingsPage.backToApp")}</span>
      </span>
    </Button>
  );
}
