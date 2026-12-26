// l10n-allow-file: synthetic browser bridge data, not shipped UI.
import { createRoot } from "react-dom/client";
import { CloudInferenceStore, type InferenceBridge } from "../../src/agent-session/acpmux/cloudV2Inference";
import { InferenceConsentHost } from "../../src/agent-session/acpmux/InferenceConsentHost";
import { setPaneLanguage } from "../../src/agent-session/acpmux/i18n";
import "../../src/pages/shared/desktop.css";
import "../../src/ui/popupSurface.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "../../src/agent-session/acpmux/inferenceConsent.css";

type Call = { kind: "ticket" | "ask"; value: string; ticket?: string };

const status = {
  state: "included",
  tier: "retained",
  offer: [
    {
      id: "included:particle-ai/particle-1",
      agent: "claude",
      model: "particle-ai/particle-1",
      name: "Particle-1",
      provider: "Particle",
      tier: "retained",
      rank: 0,
      inference_mode: "free",
      prepaid_zdr: true,
    },
  ],
  retention: {
    available: true,
    providers: ["Particle"],
    models: [{ id: "particle-ai/particle-1", name: "Particle-1" }],
    consented_at: null,
    team_required: false,
    team_enabled: false,
    can_manage_team: false,
    active: false,
    quota: [],
    free: true,
    retained_multiplier: 1,
    estimated_prompts: { zdr: 80, retained: 80 },
  },
} as const;

const agreed = {
  ...status,
  retention: { ...status.retention, active: true, consented_at: 1 },
} as const;

const answer = (inference: unknown) => ({ _meta: { "cmux.cloud": { inference } } });
const calls: Call[] = [];
const store = new CloudInferenceStore();
const bridge: InferenceBridge = {
  ticket: async (value) => {
    calls.push({ kind: "ticket", value });
    return "synthetic-agreement-ticket";
  },
  ask: async (value, ticket) => {
    calls.push({ kind: "ask", value, ...(ticket ? { ticket } : {}) });
    return answer(value === "agree" ? agreed : status);
  },
};

globalThis.__cmuxPaneStrings = (await import("../../src/agent-session/acpmux/generated/strings.json")).default;
setPaneLanguage("en");
store.connect(bridge);
store.hear(answer(status));

const root = createRoot(document.getElementById("root")!);
root.render(<InferenceConsentHost store={store} native={null} />);

declare global {
  interface Window {
    __particleInference: {
      open(): Promise<string>;
      calls(): Call[];
      resetCalls(): void;
      modeFor(place: "local" | "cloud", model: string): string | undefined;
    };
  }
}

window.__particleInference = {
  open: () => store.askConsent(),
  calls: () => calls.map((call) => ({ ...call })),
  resetCalls: () => {
    calls.length = 0;
  },
  modeFor: (place, model) => store.modeFor(place, model),
};
