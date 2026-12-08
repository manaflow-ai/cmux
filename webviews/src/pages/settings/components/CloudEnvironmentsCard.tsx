// Settings > Cloud > Environments: the account's Cloud environments and local projects, drilling into each
// project's full setup subpage via EnvironmentsSetup. It was its own Settings page until the Settings audit folded
// it into Cloud as the page's last card (Leo 2026-12-08, "ok agreed"); the composer's links still land here
// (`#/settings/cloudEnvironments?focus=<id>`, and the old `<scheme>://settings/projects/<envId>-<part>` through
// settingsLinks.ts FOLDED_PAGES).
import { t } from "../strings";
import { EnvironmentsSetup } from "./EnvironmentsSetup";

export function CloudEnvironmentsCard({ focus = null }: { focus?: string | null }) {
  return (
    <div className="group" data-card="cloudEnvironments">
      <EnvironmentsSetup title={t("settingsPage.cloudEnvironments.title")} focus={focus} />
    </div>
  );
}
