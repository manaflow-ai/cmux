// l10n-allow-file: gallery fixtures, not shipped UI.
// Settings > Cloud > Slots (cmuxterm-hq RFD 0070 piece 4), gallery only: the card is in no Settings category yet
// (no server sends a slots read), so the entry is experimental. Under, near the ceiling, and at the ceiling under each
// choice, plus one slot and the plain bar with no per-agent split. A choice applies to local state.
import { componentEntry } from "../../../gallery/format";
import type { SlotsStanding } from "../slots";

type Props = { read: SlotsStanding };

// A fixed period end, so captures never move with the clock.
const PERIOD_END = Date.UTC(2026, 11, 1, 8);
const agents = (scale: number) => [
  { name: "release-notes", hours: 180 * scale },
  { name: "flaky-test hunt", hours: 120 * scale },
  { name: "docs sweep", hours: 70 * scale },
  { name: "triage", hours: 30 * scale },
  { name: "deps bump", hours: 12 * scale },
];
const base: SlotsStanding = {
  slots: 5,
  slots_used: 3,
  pool_hours: 1000,
  used_hours: 412,
  state: "under",
  ceiling_choice: "move_local",
  usage_rate_usd: 0.148,
  period_end: PERIOD_END,
  by_agent: agents(1),
};

async function load() {
  const { SlotsCardDemo } = await import("./SlotsCard");
  return function Slots({ read }: Props) {
    return (
      <section className="settings-page" style={{ padding: 16 }}>
        <SlotsCardDemo key={JSON.stringify(read)} read={read} />
      </section>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.slots",
  title: "Cloud: Slots",
  area: "Settings",
  experimental: true,
  height: 460,
  widths: { narrow: 520, normal: 760 },
  covers: ["pages/settings/components/SlotsCard.tsx", "pages/settings/slots.ts"],
  keywords: ["slots", "pool", "ceiling", "awake hours", "cloud", "agents", "fair use"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css")]),
  variants: {
    under: {
      note: "Pro: 3 of 5 slots held, 412 of 1,000 pooled hours, split by the agents that spent them. No notice.",
      props: { read: base },
    },
    "near-82": {
      note: "The server says near: 82% of the pool. A warning names what happens at the ceiling and offers the other choice.",
      props: { read: { ...base, slots_used: 5, used_hours: 824, state: "near", by_agent: agents(2) } },
    },
    "at-ceiling-moved": {
      note: "At the ceiling with the default: the busiest agents moved to this machine, the rest paused, nothing lost.",
      props: { read: { ...base, slots_used: 2, used_hours: 1000, state: "at_ceiling", by_agent: agents(2.43) } },
    },
    "at-ceiling-billing": {
      note: "At the ceiling with Keep going: Cloud runs on at $0.148 an awake hour, with the month's amount so far.",
      props: {
        read: {
          ...base,
          slots_used: 5,
          used_hours: 1000,
          state: "at_ceiling",
          ceiling_choice: "continue",
          past_ceiling_usd: 7.4,
          by_agent: agents(2.43),
        },
      },
    },
    "one-slot": {
      note: "Free: one slot, 200 hours, no per-agent split from the server: the plain bar.",
      props: { read: { ...base, slots: 1, slots_used: 1, pool_hours: 200, used_hours: 64, by_agent: null } },
    },
  },
});
