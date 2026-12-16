// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { InferenceConsentDialog } from "./InferenceConsentDialog";

type Props = Parameters<typeof InferenceConsentDialog>[0];

const port: Props["port"] = { ticket: async () => undefined, set: async () => undefined };
const base: Props = {
  view: {
    show: true,
    provider: "Particle",
    models: ["Particle-1", "DeepSeek V4.1 Flash", "Kimi K3.1 Pro", "GLM 5.3 Flash"],
    multiplier: 3,
    free: false,
    prompts: 240,
    promptsZdr: 80,
    team: "none",
    canAgree: true,
  },
  port,
  onClose: () => undefined,
  onAgreed: () => undefined,
};

export default componentEntry<Props>({
  id: "agent-pane.inference-consent",
  title: "Shared-data consent sheet",
  area: "Agent pane",
  covers: ["agent-session/acpmux/InferenceConsentDialog.tsx#InferenceConsentDialog"],
  pane: true,
  load: () => import("./InferenceConsentDialog").then((module) => module.InferenceConsentDialog),
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 460,
  variants: {
    ask: {
      note: "The sheet a shared-data pick opens: the sheet role's glass, a title, muted body, and the shared buttons at the trailing edge, as the chat's Delete confirmation. Not now is the Return button; agreeing is never a key's default.",
      props: base,
    },
    warn: {
      note: "Settings' Zero data retention switch turned off: the same sheet with the buttons named for what each does and the two modes' usage side by side.",
      props: { ...base, warn: true },
    },
    free: {
      note: "Shared-data mode free for everyone signed in: the title says free, the lead says cmux keeps prompts and outputs to train models, and no multiple is shown.",
      props: { ...base, view: { ...base.view, free: true, multiplier: null } },
    },
    "trial-ended": {
      note: "A new chat after the free ZDR trial. Sharing needs a separate opt-in.",
      props: { ...base, view: { ...base.view, free: true, trialEnded: true, multiplier: null } },
    },
    "team-admin": {
      note: "A team admin's press also turns the mode on for the team; each member still agrees for themselves.",
      props: { ...base, view: { ...base.view, team: "admin_enables" } },
    },
    "team-member": {
      note: "A member whose admin has not allowed the mode cannot agree: the solid button is disabled and the line says who can.",
      props: { ...base, view: { ...base.view, team: "ask_admin", canAgree: false } },
    },
  },
});
