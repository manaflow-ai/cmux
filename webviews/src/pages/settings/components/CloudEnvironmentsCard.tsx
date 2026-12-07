// Settings > Projects & Setup: the account's Cloud environments and the picked one's whole setup, drawn by
// EnvironmentsSetup. The page is its own Settings category (page-layout.json `projects`); the composer's ⚙
// Environment variables item opens it (`<scheme>://settings/projects`).
import { t } from "../strings";
import { EnvironmentsSetup } from "./EnvironmentsSetup";

export function CloudEnvironmentsCard() {
  return (
    <div className="group" data-card="cloudEnvironments">
      <EnvironmentsSetup title={t("settingsPage.cloudEnvironments.title")} />
    </div>
  );
}
