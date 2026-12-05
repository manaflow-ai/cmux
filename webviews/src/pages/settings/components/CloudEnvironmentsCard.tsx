// Settings > Cloud > Cloud Environments: the account's Cloud environments and the picked one's whole setup,
// drawn by EnvironmentsSetup (self-contained, so it can move to a page of its own). The composer's ⚙
// Environment variables item opens this card (`cloud/cloudEnvironments`).
import { t } from "../strings";
import { EnvironmentsSetup } from "./EnvironmentsSetup";

export function CloudEnvironmentsCard() {
  return (
    <div className="group" data-card="cloudEnvironments">
      <EnvironmentsSetup title={t("settingsPage.projectSetup.title")} />
    </div>
  );
}
