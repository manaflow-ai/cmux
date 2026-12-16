import { useEffect, useMemo, type MouseEvent } from "react";
import type { Strings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import { AgentsStep } from "../AgentsStep";
import { OPS, type AgentRow, type AgentsState, type OnboardingState } from "../ops";
import { OnboardingContext } from "../parts";
import { useOnboardingReadiness } from "../signInReadiness";
import { OnboardingStore } from "../store";

export interface ImmersiveAgentItem {
  id: string;
  name: string;
  installed: boolean;
  signedIn: boolean;
  accountLabel?: string | null;
  installState?: "installing" | "failed" | null;
  installMessage?: string | null;
  icon?: string | null;
}

export interface ImmersiveAgentsState {
  agents: AgentsState | ImmersiveAgentItem[] | null;
  agentsLoaded?: boolean;
  signInAccounts?: OnboardingState["signInAccounts"];
  signInReadiness?: OnboardingState["signInReadiness"];
}

const HIDDEN_AGENT_IDS = new Set([
  "chief",
  "unii",
  "cloud-v2",
  "github-copilot",
  "codex-acp",
  "codex-app-server",
  "opencode-v2",
]);

const AGENT_DISPLAY_NAMES: Record<string, string> = {
  claude: "Claude Code",
  codex: "Codex",
  opencode: "OpenCode",
  antigravity: "Antigravity",
  gemini: "Gemini CLI",
  amp: "Amp",
};

const AGENT_PRIORITY: Record<string, number> = {
  claude: 0,
  codex: 1,
  opencode: 3,
  antigravity: 4,
};

function statusRank(row: AgentRow): number {
  if (row.install && row.install.state !== "installed") return 2;
  return row.auth === "signedIn" ? 0 : 1;
}

function curateAgents(agents: AgentRow[]): AgentRow[] {
  const allIds = new Set(agents.map((a) => a.id.toLowerCase()));
  const seen = new Set<string>();
  const filtered = agents.filter((agent) => {
    const id = agent.id.toLowerCase();
    if (HIDDEN_AGENT_IDS.has(id)) return false;
    if (id.endsWith("-acp") || id.endsWith("-app-server") || id.endsWith("-v2")) return false;
    const dash = id.indexOf("-");
    if (dash > 0 && allIds.has(id.slice(0, dash))) return false;
    if (seen.has(id)) return false;
    seen.add(id);
    return true;
  });

  return filtered
    .map((agent) => ({
      ...agent,
      name: AGENT_DISPLAY_NAMES[agent.id.toLowerCase()] ?? agent.name,
    }))
    .sort((a, b) => {
      // 1. Ready / Connected first, then Installed, then Available to install
      const aReady = statusRank(a);
      const bReady = statusRank(b);
      if (aReady !== bReady) return aReady - bReady;
      // 2. Priority agents (Claude Code, Codex, ...)
      const aPrio = AGENT_PRIORITY[a.id.toLowerCase()] ?? 50;
      const bPrio = AGENT_PRIORITY[b.id.toLowerCase()] ?? 50;
      if (aPrio !== bPrio) return aPrio - bPrio;
      return a.name.localeCompare(b.name);
    });
}

// A live web reload can still be paired with the previous native payload.
function legacyState(agents: ImmersiveAgentItem[], loaded: boolean): AgentsState {
  return {
    rows: agents.map((agent) => ({
      id: agent.id,
      name: agent.name,
      auth: agent.signedIn ? "signedIn" : "signedOut",
      offersSignIn: agent.installed && !agent.signedIn,
      icon: agent.icon ? { src: agent.icon, template: false } : null,
      install: agent.installed ? undefined : { state: agent.installState ?? "idle", message: agent.installMessage },
    })),
    loaded,
    signingIn: null,
    signInFailed: false,
  };
}

export function ImmersiveAgentsList({
  client,
  state,
  strings,
  onInlineSignInChange,
}: {
  client: PageClient;
  state: ImmersiveAgentsState;
  strings: Strings;
  onInlineSignInChange: (active: boolean) => void;
}) {
  const { agents: input, agentsLoaded, signInAccounts, signInReadiness } = state;
  const agents = useMemo(() => {
    const snapshot = Array.isArray(input) ? legacyState(input, agentsLoaded === true) : input;
    return snapshot ? { ...snapshot, rows: curateAgents(snapshot.rows) } : null;
  }, [input, agentsLoaded]);
  const store = useMemo(() => new OnboardingStore(client), [client]);
  const readiness = useOnboardingReadiness(
    store,
    { agents, signInAccounts, signInReadiness },
    {
      onInlineSignInChange,
      preferAgentAuth: true,
    },
  );
  const context = useMemo(() => ({ strings, store }), [strings, store]);

  useEffect(() => {
    const focused = () => void client.call(OPS.focused, {}).catch(() => {});
    window.addEventListener("focus", focused);
    return () => window.removeEventListener("focus", focused);
  }, [client]);

  // The native handoff clears the immersive overlay before the browser opens.
  const openLink = (event: MouseEvent<HTMLDivElement>) => {
    const target = event.target;
    if (!(target instanceof Element)) return;
    const href = target.closest("a[href]")?.getAttribute("href");
    if (!href) return;
    event.preventDefault();
    void client.call("cmux.onboarding.agents.openPage", { url: href }).catch((error: unknown) => {
      console.warn("onboarding: could not open agent setup link", error);
    });
  };

  return (
    <OnboardingContext.Provider value={context}>
      <div className="imm-agents" onClickCapture={openLink}>
        <AgentsStep agents={agents} look="compact" readiness={readiness} />
      </div>
    </OnboardingContext.Provider>
  );
}
