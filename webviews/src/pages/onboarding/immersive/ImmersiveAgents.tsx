// Immersive Agents stage list: restores the original curated agent indexing and dark-glass rows
// (Connected / Ready first, then Installed, then Available to install) while wiring both in-place
// OAuth/device-code account sign-in (`cmux.onboarding.accounts.run` + `DeviceSignInCard`) and
// terminal sign-in (`agentSignIn`) through onboarding's hand-off route.
import { useEffect, useMemo, useRef } from "react";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import type { Strings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import { tr, trFormat } from "./immStrings";
import type { AccountFamily, AccountRunParams, AccountRunResult } from "../../shared/signIn/accountSignIn";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { agentFamily } from "../../shared/signIn/ProviderReadiness";
import { useAccountSignIn, type AccountSignInTransport } from "../../shared/signIn/useAccountSignIn";
import { OPS, type OnboardingOps, type OnboardingState } from "../ops";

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
  agentsLoaded: boolean;
  agents: ImmersiveAgentItem[];
  signInAccounts?: OnboardingState["signInAccounts"];
  signInReadiness?: OnboardingState["signInReadiness"];
  /** The walk's flags: the empty list names Cloud agents only while Cloud is on. */
  featureFlags?: { cloud?: boolean };
}

const HIDDEN_AGENT_IDS = new Set(["chief", "unii", "cloud-v2", "codex-acp", "codex-app-server", "opencode-v2"]);

const AGENT_DISPLAY_NAMES: Record<string, string> = {
  claude: "Claude Code",
  codex: "Codex",
  "github-copilot": "GitHub Copilot",
  opencode: "OpenCode",
  antigravity: "Antigravity",
  gemini: "Gemini CLI",
  amp: "Amp",
};

const AGENT_PRIORITY: Record<string, number> = {
  claude: 0,
  codex: 1,
  "github-copilot": 2,
  opencode: 3,
  antigravity: 4,
};

function curateAgents(agents: ImmersiveAgentItem[]): ImmersiveAgentItem[] {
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
      const aReady = a.installed && a.signedIn ? 0 : a.installed ? 1 : 2;
      const bReady = b.installed && b.signedIn ? 0 : b.installed ? 1 : 2;
      if (aReady !== bReady) return aReady - bReady;
      // 2. Priority agents (Claude Code, Codex, ...)
      const aPrio = AGENT_PRIORITY[a.id.toLowerCase()] ?? 50;
      const bPrio = AGENT_PRIORITY[b.id.toLowerCase()] ?? 50;
      if (aPrio !== bPrio) return aPrio - bPrio;
      return a.name.localeCompare(b.name);
    });
}

export function ImmersiveAgentsList({
  client,
  state,
  send,
  strings,
  onInlineSignInChange,
}: {
  client: PageClient | null;
  state: ImmersiveAgentsState;
  send: (action: string, extra?: Record<string, unknown>) => void;
  strings?: Strings;
  onInlineSignInChange?: (active: boolean) => void;
}) {
  const sendRef = useRef(send);
  sendRef.current = send;
  const onInlineChangeRef = useRef(onInlineSignInChange);
  onInlineChangeRef.current = onInlineSignInChange;

  const transport = useMemo<AccountSignInTransport>(
    () => ({
      run: async (params: AccountRunParams): Promise<AccountRunResult> => {
        if (!client) return { ok: false, error: { code: "cmux.onboarding.no_host" } };
        try {
          return {
            ok: true,
            value: await client.call<OnboardingOps["cmux.onboarding.accounts.run"][1]>(OPS.accountsRun, params),
          };
        } catch (error) {
          return { ok: false, error };
        }
      },
      fallback: (family) => {
        sendRef.current("agentSignIn", { id: family });
      },
    }),
    [client],
  );

  const signIn = useAccountSignIn(transport);
  const inlineActive = signIn.running != null;

  useEffect(() => {
    onInlineChangeRef.current?.(inlineActive);
  }, [inlineActive]);

  useEffect(() => {
    return () => {
      onInlineChangeRef.current?.(false);
    };
  }, []);

  // Re-check agents and account sign-ins whenever the stage regains focus after browser/terminal login.
  useEffect(() => {
    const focused = () => void client?.call(OPS.focused, {}).catch(() => {});
    window.addEventListener("focus", focused);
    return () => window.removeEventListener("focus", focused);
  }, [client]);

  const providers = Array.isArray(state.signInReadiness?.providers) ? state.signInReadiness.providers : null;
  const accounts = state.signInAccounts ?? [];
  const accountFor = (family: AccountFamily): string | null => {
    const account = providers?.find((p) => p.family === family)?.account;
    return account && accounts.some((row) => row.id === account) ? account : null;
  };

  const handleSignIn = (agent: ImmersiveAgentItem) => {
    const family = agentFamily(agent.id.toLowerCase());
    if (family && providers) {
      signIn.start(family, accountFor(family), undefined, () => send("agentSignIn", { id: agent.id }));
      return;
    }
    send("agentSignIn", { id: agent.id });
  };

  const visibleAgents = curateAgents(state.agents ?? []);

  return (
    <div className="imm-row-list imm-agents-list">
      {!state.agentsLoaded && visibleAgents.length === 0 ? (
        <div className="imm-row" style={{ justifyContent: "center", padding: "24px 16px" }}>
          <span className="imm-row-detail">
            {tr(strings, "onboarding.imm.agents.checking", "Checking installed coding agents…")}
          </span>
        </div>
      ) : visibleAgents.length === 0 ? (
        <div className="imm-row" style={{ flexDirection: "column", padding: "16px", textAlign: "center" }}>
          <span className="imm-row-title">
            {tr(strings, "onboarding.imm.agents.noneTitle", "No local agent CLIs detected yet")}
          </span>
          <span className="imm-row-detail">
            {state.featureFlags?.cloud
              ? tr(
                  strings,
                  "onboarding.imm.agents.noneDetail",
                  "You can use Cloud agents or install Claude Code and Codex anytime.",
                )
              : tr(strings, "onboarding.imm.agents.noneDetailLocal", "You can install Claude Code and Codex anytime.")}
          </span>
        </div>
      ) : (
        visibleAgents.map((agent) => {
          const family = agentFamily(agent.id.toLowerCase());
          const activeSignIn = family && signIn.running?.family === family ? signIn.running : null;
          const isSignedIn = agent.signedIn || (activeSignIn?.view.state === "signedIn" && agent.installed);
          const showInlineCard = activeSignIn != null && activeSignIn.view.state !== "signedIn";
          const detailText =
            agent.installState === "installing"
              ? tr(strings, "onboarding.agents.installing", "Installing…")
              : agent.installState === "failed"
                ? tr(strings, "onboarding.imm.agents.status.failed", "Install failed")
                : !agent.installed
                  ? tr(strings, "onboarding.imm.agents.status.available", "Available to install")
                  : isSignedIn
                    ? tr(strings, "onboarding.imm.agents.status.connected", "Connected")
                    : tr(strings, "onboarding.imm.agents.status.installed", "Installed");

          return (
            <div
              key={agent.id}
              className="imm-row"
              data-agent={agent.id}
              data-signing={showInlineCard ? "true" : undefined}
            >
              <div className="imm-row-main">
                <div className="imm-row-left">
                  {agent.icon ? (
                    <img className="imm-agent-icon" src={agent.icon} alt="" />
                  ) : (
                    <span className="imm-agent-icon imm-agent-icon--mark" aria-hidden="true">
                      <AgentMark agent={agent.id} size={22} />
                    </span>
                  )}
                  <div className="imm-row-copy">
                    <div className="imm-row-title">{agent.name}</div>
                    {agent.installState === "failed" && agent.installMessage ? (
                      <Tooltip /* tooltip-allow: surfaces installer failure reason */ label={agent.installMessage}>
                        <div className="imm-row-detail" data-ok={isSignedIn ? "true" : undefined}>
                          {detailText}
                        </div>
                      </Tooltip>
                    ) : (
                      <div className="imm-row-detail" data-ok={isSignedIn ? "true" : undefined}>
                        {detailText}
                      </div>
                    )}
                  </div>
                </div>

                {agent.installState === "installing" ? (
                  <span className="imm-row-detail">{tr(strings, "onboarding.agents.installing", "Installing…")}</span>
                ) : !agent.installed ? (
                  <Button
                    bare
                    type="button"
                    className="imm-subtle-capsule"
                    aria-label={trFormat(strings, "onboarding.agents.install.named", "Install %@", agent.name)}
                    onClick={() => send("agentInstall", { id: agent.id })}
                  >
                    {tr(strings, "onboarding.agents.install", "Install")}
                  </Button>
                ) : isSignedIn ? (
                  <span className="imm-status-ok">✓ {tr(strings, "signIn.ready.ready", "Ready")}</span>
                ) : showInlineCard ? null : (
                  <Button
                    bare
                    type="button"
                    className="imm-subtle-capsule"
                    aria-label={trFormat(strings, "onboarding.imm.agents.signIn.named", "Sign In to %@", agent.name)}
                    onClick={() => handleSignIn(agent)}
                  >
                    {tr(strings, "onboarding.agents.signIn", "Sign In")}
                  </Button>
                )}
              </div>

              {showInlineCard && family && (
                <div className="imm-row-signin">
                  <DeviceSignInCard family={family} view={activeSignIn.view} look="inline" {...signIn.card} />
                </div>
              )}
            </div>
          );
        })
      )}
    </div>
  );
}
