// Settings > Cloud > Environments: the account's Cloud environments and the picked one's whole setup, drawn by
// EnvironmentsSetup. It was its own Projects & Setup page until the Settings audit folded it into Cloud as the
// page's last card (Leo 2026-12-08, "ok agreed"); the composer's ⚙ Environment variables panel opens it on the
// chat's environment (`#/settings/cloudEnvironments?focus=<environment id>`; the old
// `<scheme>://settings/projects/<environment id>` still lands here, settingsLinks.ts FOLDED_PAGES).
import { t } from "../strings";
import { EnvironmentsSetup } from "./EnvironmentsSetup";

export function CloudEnvironmentsCard({ focus = null }: { focus?: string | null }) {
  return (
    <div className="group" data-card="cloudEnvironments">
      <EnvironmentsSetup title={t("settingsPage.cloudEnvironments.title")} focus={focus} />
    </div>
  );
}
