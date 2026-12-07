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
          onBuyCredits={noop}
          onSeats={noop}
          onSharedData={noop}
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
  covers: [
    "pages/settings/components/BillingCard.tsx",
    "pages/settings/components/BillingInference.tsx",
    "pages/settings/components/billingCard.css",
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
      note: "NEXT Pro mid-period: standard hours, active machines, memory, snapshots, Upgrade and Manage Billing.",
      props: { state: "midUsage" },
    },
    "included-models": {
      note: "NEXT Pro with AI models included: this month's model use, in plan credits, of the plan's monthly amount.",
      props: { state: "includedModels" },
    },
    "zero-usage": { note: "NEXT Plus new period: every meter at zero of its limit.", props: { state: "zeroUsage" } },
    "at-cap": {
      note: "NEXT Max at capacity: hours and machines at their limit, spend past plan near cap, one read missing.",
      props: { state: "overLimit" },
    },
    "inference-credits": {
      note: "NEXT Plus with Inference & Credits: quotas as a share used, the shared-data multiple, wallets, packs.",
      props: { state: "inferenceCredits" },
    },
    "two-balances": {
      note: "NEXT Pro where model usage credits and Cloud machine minutes are bought apart: the plan's price and the three plans with the current one marked, then each balance with its own packs.",
      props: { state: "twoBalances" },
    },
    "signed-out": { note: "No one is signed in: one plain line, no buttons.", props: { state: "signedOut" } },
    loading: { note: "The first read in flight.", props: { state: "loading" } },
    failed: { note: "The read failed: one line with Try Again.", props: { state: "failed" } },
  },
});
