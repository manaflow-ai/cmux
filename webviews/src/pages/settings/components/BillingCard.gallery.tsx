// Settings > Accounts > Billing: the card in each state,
// drawn from mockBilling.ts, the shapes `cmux billing usage --json` answers. Buttons do nothing here.
import { componentEntry } from "../../../gallery/format";
import type { MockBillingState } from "../mockBilling";

type Props = { state: MockBillingState | "failed" };

async function load() {
  const { installCatalog } = await import("../strings");
  installCatalog((await import("../generated/strings.json")).default);
  const [{ BillingCardView }, { mockBilling }] = await Promise.all([import("./BillingCard"), import("../mockBilling")]);
  return function BillingCardGallery({ state }: Props) {
    const noop = () => {};
    return (
      <section className="settings-page" style={{ padding: 16 }}>
        <BillingCardView
          summary={state === "failed" ? null : mockBilling[state]}
          failed={state === "failed"}
          onRetry={noop}
          onManage={noop}
          onChoosePlan={noop}
        />
      </section>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.billing",
  title: "Billing and Usage",
  area: "Settings",
  height: 640,
  widths: { narrow: 520, normal: 760 },
  covers: ["pages/settings/components/BillingCard.tsx", "pages/settings/mockBilling.ts"],
  keywords: ["billing", "plan", "usage", "meters", "payment", "cloud"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css")]),
  variants: {
    "no-plan": { note: "No plan: Choose a Plan, no meters.", props: { state: "noPlan" } },
    "plan-no-card": {
      note: "A plan the server reports with no card on file: usage shows, no Manage button.",
      props: { state: "planNoCard" },
    },
    "mid-usage": {
      note: "Pro mid-period: hours near 40%, memory with no limit, a card on file.",
      props: { state: "midUsage" },
    },
    "over-limit": {
      note: "Hours and machines at their limit, spend past the plan near its cap, one read missing.",
      props: { state: "overLimit" },
    },
    failed: { note: "The read failed: one line with Try Again.", props: { state: "failed" } },
  },
});
