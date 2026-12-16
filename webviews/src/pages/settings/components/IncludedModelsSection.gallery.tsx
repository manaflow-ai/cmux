// Settings > Models > Included models: the section in each state the backend can answer
// (cloud-ts protocol ext/model-route.ts `InferenceStatus`).
import { componentEntry } from "../../../gallery/format";
import type { InferenceTiers } from "../../../agent-session/acpmux/inferenceConsent";

type Props = { state: "zdr" | "shared" | "teamOff" | "teamAdmin" | "noMultiple" };

const retention = (over: Partial<NonNullable<InferenceTiers["retention"]>> = {}) => ({
  available: true,
  providers: ["Particle"],
  models: [{ id: "particle-ai/particle-1", name: "Particle-1" }],
  consented_at: null,
  team_required: false,
  team_enabled: false,
  can_manage_team: false,
  active: false,
  quota: [],
  retained_multiplier: 7.5 as number | null,
  ...over,
});
const status = (tier: "zdr" | "retained", over: Partial<NonNullable<InferenceTiers["retention"]>> = {}) =>
  ({
    state: "included",
    tier,
    offer: [
      {
        id: "included:particle-ai/particle-1",
        agent: "claude",
        model: "particle-ai/particle-1",
        name: "Particle-1",
        provider: "Particle",
        tier,
        rank: 1,
        preselect: "no_login",
      },
    ],
    retention: retention(over),
  }) satisfies InferenceTiers;

const STATES: Record<Props["state"], InferenceTiers> = {
  zdr: status("zdr"),
  shared: status("retained", { active: true, consented_at: 1 }),
  teamOff: status("zdr", { team_required: true }),
  teamAdmin: status("zdr", { team_required: true, can_manage_team: true }),
  noMultiple: status("zdr", { retained_multiplier: null }),
};

async function load() {
  await import("../paneStrings");
  const { IncludedModelsView } = await import("./IncludedModelsSection");
  return function IncludedModelsGallery({ state }: Props) {
    const noop = () => {};
    return (
      <section className="settings-page" style={{ padding: 16 }}>
        <IncludedModelsView tiers={STATES[state]} onZdr={noop} onTeam={noop} />
      </section>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.cloud-included-models",
  title: "Included models",
  area: "Settings",
  height: 320,
  widths: { narrow: 520, normal: 760 },
  covers: ["pages/settings/components/IncludedModelsSection.tsx"],
  keywords: ["cloud", "included", "inference", "particle", "shared-data", "zero data retention", "consent"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css")]),
  variants: {
    zdr: {
      note: "Everyone's default: the model, and the Zero data retention switch on, with what turning it off gives (the backend's multiple).",
      props: { state: "zdr" },
    },
    shared: {
      note: "Zero data retention turned off: who may keep the data; turning it back on is immediate.",
      props: { state: "shared" },
      play: async (ctx) => {
        const note = () => ctx.document.querySelector<HTMLElement>("[data-included-zdr-note]");
        await ctx.waitFor(() => (note()?.clientWidth ?? 0) > 0);
        const text = note()!;
        if (text.scrollWidth > text.clientWidth + 1 || text.scrollHeight > text.clientHeight + 1)
          throw new Error("The data sharing notice is truncated");
      },
    },
    "team-off": {
      note: "A team member whose admin has not enabled sharing: the switch stays on and says why.",
      props: { state: "teamOff" },
    },
    "team-admin": { note: "A team admin: the team's own switch below.", props: { state: "teamAdmin" } },
    "no-multiple": { note: "The backend names no multiple: none is said.", props: { state: "noMultiple" } },
  },
});
