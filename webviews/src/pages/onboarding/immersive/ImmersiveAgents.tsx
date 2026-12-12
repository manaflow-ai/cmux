// The immersive Agents stage's list: the card's own Agents list (../AgentsStep.tsx), not a second one.
// The host sends the card's `agents`, `signInAccounts` and `signInReadiness` in the immersive state and
// answers the card's ops (`cmux.onboarding.agents.signIn`, `.install`, `cmux.onboarding.accounts.run`),
// so a missing agent offers Install, a signed-out one Sign In (in place where the provider can, else its
// terminal tab), with Settings > Agents > Harnesses' reader and acpmux's status behind every row.
// immersive.css dresses it for the glass card. Each Sign In or Install steps the stage aside through
// the host's one hand-off route, so the login, the browser page or the Terminal opens in front.
import { useEffect, useMemo, useRef } from "react";
import type { Strings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import { AgentsStep } from "../AgentsStep";
import type { AgentAuth, AgentsState, OnboardingState } from "../ops";
import { OnboardingContext } from "../parts";
import { useOnboardingReadiness } from "../signInReadiness";
import { OnboardingStore } from "../store";

type LegacyAgent = {
  id?: unknown;
  name?: unknown;
  installed?: unknown;
  signedIn?: unknown;
};

export type ImmersiveAgentsInput = AgentsState | LegacyAgent[] | null | undefined;

function normalizeAgents(input: ImmersiveAgentsInput): AgentsState | null {
  if (!Array.isArray(input)) return (input as AgentsState | null) ?? null;
  const rows = input
    .filter((item): item is LegacyAgent => item != null && typeof item === "object")
    .filter((item) => item.id !== "github-copilot")
    .map((item, index) => {
      const id = typeof item.id === "string" && item.id.length > 0 ? item.id : `agent-${index}`;
      const installed = item.installed === true;
      const signedIn = item.signedIn === true;
      const auth: AgentAuth = signedIn ? "signedIn" : "signedOut";
      return {
        id,
        name: id === "claude" ? "Claude Code" : typeof item.name === "string" ? item.name : id,
        auth,
        offersSignIn: !signedIn,
        icon: null,
        ...(installed ? {} : { install: { state: "idle" as const } }),
      };
    });
  return { rows, loaded: true, signingIn: null, signInFailed: false };
}

/** The part of the immersive state the list reads: the card's own keys. */
export interface ImmersiveAgentsState {
  agents: ImmersiveAgentsInput;
  signInAccounts?: OnboardingState["signInAccounts"];
  signInReadiness?: OnboardingState["signInReadiness"];
}

export function ImmersiveAgentsList({
  client,
  strings,
  state,
  onOpenLink,
}: {
  client: PageClient | null;
  strings: Strings;
  state: ImmersiveAgentsState;
  /** A link in the list (a vendor's install page, the sign-in card's Manage): the host opens it through the
   *  hand-off route (the stage steps aside). It rejects when the host refused it. */
  onOpenLink: (url: string) => Promise<unknown>;
}) {
  const agents = useMemo(() => normalizeAgents(state.agents), [state.agents]);
  // Not started: the immersive root already follows the host's stream; this store only carries the
  // card's gestures and holds the newest state for the sign-in controller's fallback.
  const store = useMemo(() => new OnboardingStore(client), [client]);
  const shared = useMemo(() => ({ ...(state as unknown as OnboardingState), agents }), [agents, state]);
  useEffect(() => {
    store.set(shared);
  }, [store, shared]);
  const readiness = useOnboardingReadiness(store, shared);
  const value = useMemo(() => ({ strings, store }), [strings, store]);
  // Back on the stage (after a Sign In, an Install's guide, a sign-in page): the host checks the agents
  // and the providers' sign-ins again, as the card does on focus.
  useEffect(() => {
    const focused = () => void client?.call("cmux.onboarding.focused", {}).catch(() => {});
    window.addEventListener("focus", focused);
    return () => window.removeEventListener("focus", focused);
  }, [client]);
  // Every web link in the list (a vendor's setup guide, the sign-in card's Manage) goes to the host, which opens it
  // with the stage stepped aside. A refusal is never swallowed: it is logged and the link opens as the card's does.
  const box = useRef<HTMLDivElement>(null);
  const open = useRef(onOpenLink);
  useEffect(() => {
    open.current = onOpenLink;
  });
  useEffect(() => {
    const el = box.current;
    if (!el) return;
    const click = (event: MouseEvent) => {
      const href = (event.target as Element | null)?.closest?.("a[href]")?.getAttribute("href");
      if (!href || !/^https?:\/\//i.test(href)) return;
      event.preventDefault();
      open.current(href).catch((error: unknown) => {
        console.warn("onboarding: the host refused a link; opening it as the card does", href, error);
        window.open(href, "_blank", "noopener,noreferrer");
      });
    };
    el.addEventListener("click", click, true);
    return () => el.removeEventListener("click", click, true);
  }, []);
  return (
    <OnboardingContext.Provider value={value}>
      <div className="imm-agents" ref={box}>
        <AgentsStep agents={agents} look="list" readiness={readiness} />
      </div>
    </OnboardingContext.Provider>
  );
}
