// Settings > Projects & Setup: the account's Cloud environments and the picked one's whole setup, drawn by
// EnvironmentsSetup. The page is its own Settings category (page-layout.json `projects`); the composer's ⚙
// Environment variables panel opens it on the chat's environment (`<scheme>://settings/projects/<environment id>`,
// the route's focus).
import { t } from "../strings";
import { EnvironmentsSetup } from "./EnvironmentsSetup";

export function CloudEnvironmentsCard({ focus = null }: { focus?: string | null }) {
  return (
    <div className="group" data-card="cloudEnvironments">
      <EnvironmentsSetup title={t("settingsPage.cloudEnvironments.title")} focus={focus} />
    </div>
  );
}
