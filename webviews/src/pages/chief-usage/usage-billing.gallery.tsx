// l10n-allow-file: gallery fixtures, not shipped UI.
// Usage & Billing (cmux-page://cmux.chief-usage/; the profile menu's Usage row, `usage.open`): the same
// UsageBillingPage main.tsx mounts, over the mock plan (settings/mockBilling.ts) and the mock Chief
// ledger instead of the host bridge. Three layouts of the same parts; `stacked` ships.
import { useEffect, useState } from "react";
import { componentEntry } from "../../gallery/format";
import type { MockBillingState } from "../settings/mockBilling";
import { createStrings } from "../shared/i18n";
import { BillingStore } from "./billing";
import table from "./generated/strings.json";
import { MockUsageBillingProvider, type MockUsageKind } from "./mockProvider";
import { ChiefUsageStore } from "./store";
import { UsageBillingPage, type UsageBillingLayout } from "./UsageBillingPage";

type Props = {
  layout?: UsageBillingLayout;
  billing?: MockBillingState | "signedOut";
  chief?: MockUsageKind | "none";
};

function UsageBillingGallery({ layout = "stacked", billing = "midUsage", chief = "busy" }: Props) {
  const [stores] = useState(() => {
    const client = new MockUsageBillingProvider(billing, chief);
    return { billing: new BillingStore(client), chief: new ChiefUsageStore(client, { window: "30d" }) };
  });
  const [strings] = useState(() => createStrings(table));
  useEffect(() => {
    void stores.billing.load();
    void stores.chief.start();
  }, [stores]);
  return <UsageBillingPage billing={stores.billing} chief={stores.chief} strings={strings} layout={layout} />;
}

export default componentEntry<Props>({
  id: "pages.usage-billing",
  title: "Usage & Billing",
  area: "Pages",
  height: 1600,
  widths: { narrow: 380, normal: 680, wide: 960 },
  covers: [
    "page:cmux.chief-usage",
    "pages/chief-usage/UsageBillingPage.tsx",
    "pages/chief-usage/billing.ts",
    "pages/chief-usage/ChiefUsagePage.tsx",
  ],
  keywords: ["usage", "billing", "plan", "upgrade", "cloud", "models", "cost", "credits"],
  load: async () => UsageBillingGallery,
  styles: async () => {
    await import("../shared/pageBase.css");
    await import("../../ui/ui.css");
    await import("./styles.css");
  },
  variants: {
    stacked: {
      note: "Recommended, ships. Plan, Model usage (included models, credits, then the agents on this Mac) and Cloud as three parts on one scroll: every number Leo asked about without a click, the same reading order as Settings' cards.",
      props: { layout: "stacked" },
    },
    overview: {
      note: "Alternative: four tiles up top (plan, agents' spend, included models, machine hours) over the same parts. Rejected: the tiles repeat numbers the parts show a line lower.",
      props: { layout: "overview" },
    },
    tabs: {
      note: "Alternative: Plan, Model usage and Cloud as tabs, one at a time. Rejected: the number you came for can be behind a tab, and the page is short enough to scroll.",
      props: { layout: "tabs" },
    },
    release: {
      note: "A build with no local Chief (Release): Model usage shows the included models only.",
      props: { chief: "none", billing: "includedModels" },
    },
    noPlan: { note: "Signed in with no plan: Choose Plan.", props: { billing: "noPlan" } },
    overLimit: { note: "A meter past its limit: Upgrade leads.", props: { billing: "overLimit" } },
    signedOut: {
      note: "No one signed in: Sign In, and the agents on this Mac still show.",
      props: { billing: "signedOut" },
    },
  },
});
