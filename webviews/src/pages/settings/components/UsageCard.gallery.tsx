// Settings > Usage: the card in each state, drawn from mockUsage.ts, the shapes `_acpmux/accounts/usage`
// answers (times relative to the gallery clock).
import { componentEntry } from "../../../gallery/format";
import type { MockUsageState } from "../mockUsage";

type Props = { state: MockUsageState | "loading" | "failed" };

async function load() {
  const { installCatalog } = await import("../strings");
  installCatalog((await import("../generated/strings.json")).default);
  const [{ UsageCardView }, { mockUsage }] = await Promise.all([import("./UsageCard"), import("../mockUsage")]);
  return function UsageCardGallery({ state }: Props) {
    const noop = () => {};
    const now = Date.now();
    return (
      <section className="settings-page" style={{ padding: 16 }}>
        <UsageCardView
          data={state === "loading" || state === "failed" ? null : mockUsage(now)[state]}
          loading={state === "loading"}
          error={state === "failed"}
          onRefresh={noop}
          now={now}
        />
      </section>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.usage",
  title: "Usage",
  area: "Settings",
  height: 640,
  widths: { narrow: 520, normal: 760 },
  covers: ["pages/settings/components/UsageCard.tsx", "pages/settings/mockUsage.ts"],
  keywords: ["usage", "limits", "plan", "claude", "codex", "5-hour", "weekly"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css")]),
  variants: {
    "two-accounts": {
      note: "Claude Max (5-hour 42%, Weekly 18%, Weekly · Opus 7%) and Codex Pro (5-hour 12%, Weekly 64%).",
      props: { state: "twoAccounts" },
    },
    "near-limit": {
      note: "Claude's 5-hour window at 96% (danger) and Weekly at 83% (warning).",
      props: { state: "nearLimit" },
    },
    "claude-no-data": {
      note: "A Claude account with no limits yet shows the daemon's note; two Claude accounts mark the default.",
      props: { state: "claudeNoData" },
    },
    "skipped-keychain": {
      note: "A Codex login in the keychain is skipped with its note.",
      props: { state: "skippedKeychain" },
    },
    empty: { note: "No Claude or Codex account signed in.", props: { state: "empty" } },
    "older-daemon": {
      note: "An older agent service without the usage read: one plain line.",
      props: { state: "unavailable" },
    },
    loading: { note: "The first read in flight.", props: { state: "loading" } },
    failed: { note: "The read failed: one line; Refresh tries again.", props: { state: "failed" } },
  },
});
