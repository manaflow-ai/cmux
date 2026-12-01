// Settings > Accounts > Billing: the card in each state,
// drawn from mockBilling.ts, the shapes `cmux billing usage --json` answers.
import { componentEntry } from "../../../gallery/format";
import type { MockBillingState } from "../mockBilling";

type Props = { state: MockBillingState | "failed" | "signedOut" | "loading" };

async function load() {
  const { installCatalog } = await import("../strings");
  installCatalog((await import("../generated/strings.json")).default);
  const [{ BillingCardView }, { mockBilling }] = await Promise.all([import("./BillingCard"), import("../mockBilling")]);
  return function BillingCardGallery({ state }: Props) {
    const noop = () => {};
    return (
      <section className="settings-page" style={{ padding: 16 }}>
        <BillingCardView
          summary={state === "failed" || state === "signedOut" || state === "loading" ? null : mockBilling[state]}
          failed={state === "failed" || state === "signedOut"}
          signedOut={state === "signedOut"}
          loading={state === "loading"}
          onRetry={noop}
          onUpgrade={noop}
          onManageBilling={noop}
        />
      </section>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.billing",
  title: "Billing and Usage",
  area: "Settings",
  height: 1100,
  widths: { narrow: 520, normal: 760 },
  covers: [
    "pages/settings/components/BillingCard.tsx",
    "pages/settings/components/BillingUsageDetail.tsx",
    "pages/settings/mockBilling.ts",
  ],
  keywords: ["billing", "plan", "usage", "meters", "payment", "cloud"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css")]),
  variants: {
    "no-plan": { note: "No plan: Choose Plan button, no meters.", props: { state: "noPlan" } },
    "plan-no-card": {
      note: "A plan the server reports with no card on file: usage shows with Manage Billing.",
      props: { state: "planNoCard" },
    },
    "mid-usage": {
      note: "NEXT Pro mid-period: meters, How usage counts (time left on the standard machine), the period, and machine hours by day.",
      props: { state: "midUsage" },
    },
    "zero-usage": { note: "NEXT Plus new period: every meter at zero of its limit.", props: { state: "zeroUsage" } },
    "at-cap": {
      note: "NEXT Max at capacity: hours and machines at their limit, spend past plan near cap, one read missing.",
      props: { state: "overLimit" },
    },
    "quiet-month": {
      note: "NEXT Plus with no machine awake in 30 days: How usage counts and the period, the chart says nothing ran.",
      props: { state: "quietMonth" },
    },
    "hidden-machines": {
      note: "A member who cannot see every machine: usage by day with the may-read-low note.",
      props: { state: "hiddenMachines" },
    },
    "signed-out": { note: "No one is signed in: one plain line, no buttons.", props: { state: "signedOut" } },
    loading: { note: "The first read in flight.", props: { state: "loading" } },
    failed: { note: "The read failed: one line with Try Again.", props: { state: "failed" } },
  },
});
