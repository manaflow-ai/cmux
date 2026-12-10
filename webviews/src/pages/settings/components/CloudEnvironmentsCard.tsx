// Settings > Environments: the account's Cloud environments and local projects, drilling into each
// project's full setup subpage via EnvironmentsSetup. The page is its own Settings category
// (page-layout.json `projects`, titled "Environments"); the composer's Cloud options rows deep-link
// directly into a project's subpage and exact section (`<scheme>://settings/projects/<envId>-<part>`).
import { t } from "../strings";
import { EnvironmentsSetup } from "./EnvironmentsSetup";

export function CloudEnvironmentsCard({ focus = null }: { focus?: string | null }) {
  return (
    <div className="group" data-card="cloudEnvironments">
      <EnvironmentsSetup title={t("settingsPage.cloudEnvironments.title")} focus={focus} />
    </div>
  );
}
