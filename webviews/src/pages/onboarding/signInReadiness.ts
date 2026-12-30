// The agents step's in-place sign-in (logins done right): the rows AgentsStep draws, built from the
// host's state. The daemon decides where each provider stands (`signInReadiness`: not installed,
// sign-in required, ready), except installed, which is the agents list's (a listed agent is installed);
// the page never re-derives it and only lays its own moments over it:
// installing from the agents rows, and a sign-in in progress (starting, the code, expired, failed,
// signed in) from the shared controller (shared/signIn/useAccountSignIn.ts) that Settings runs too,
// here over `cmux.onboarding.accounts.run`. A host without `signInReadiness` gets nothing, and the
// list is as it was.
import { useEffect, useLayoutEffect, useMemo, useRef } from "react";
import type { Strings } from "../shared/i18n";
import type { AccountFamily, AccountRunParams, SignInFamily, SignInView } from "../shared/signIn/accountSignIn";
import type { ActiveSignIn } from "../shared/signIn/AccountSwitcher";
import { agentFamily, type ProviderReadinessProps, type ReadinessRow } from "../shared/signIn/ProviderReadiness";
import { useSignInStrings } from "../shared/signIn/strings";
import { useAccountSignIn, type AccountSignInTransport } from "../shared/signIn/useAccountSignIn";
import { OPS, type OnboardingState } from "./ops";
import type { OnboardingStore } from "./store";

/** Why a sign-in ended without an account, in the row's one line. */
function failureReason(strings: Strings, view: SignInView): string {
  if (view.state === "expired") return strings.t("signIn.expired");
  if (view.state === "failed" && view.reason === "cancelled") return strings.t("signIn.failed.cancelled");
  if (view.state === "failed" && view.reason === "shared_machine") return strings.t("signIn.failed.sharedMachine");
  return strings.t("signIn.failed.other");
}

/** The agent row that installs or signs in to a provider (Claude Code: Claude, Codex: ChatGPT). */
type ReadinessState = Pick<OnboardingState, "agents" | "signInAccounts" | "signInReadiness">;

const EMPTY_OPTIONS: { onInlineSignInChange?: (active: boolean) => void; preferAgentAuth?: boolean } = {};

function agentFor(state: ReadinessState, family: SignInFamily) {
  const rows = state.agents?.rows;
  if (!rows) return undefined;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (agentFamily(row.id) === family) return row;
  }
  return undefined;
}

function accountName(accounts: ReadinessState["signInAccounts"], id: string | null | undefined): string | undefined {
  if (!accounts || !id) return undefined;
  for (let i = 0; i < accounts.length; i += 1) {
    if (accounts[i]!.id === id) return accounts[i]!.name;
  }
  return undefined;
}

/** The rows, or null when the host does not send the providers' readiness. */
export function readinessRows(
  state: ReadinessState | null,
  running: ActiveSignIn | null,
  strings: Strings,
  preferAgentAuth = false,
): ReadinessRow[] | null {
  const providers = state?.signInReadiness?.providers;
  if (!state || !Array.isArray(providers)) return null;
  const accounts = state.signInAccounts;
  const out: ReadinessRow[] = [];
  for (let i = 0; i < providers.length; i += 1) {
    const provider = providers[i]!;
    const family = provider.family;
    const shown = provider.label ?? accountName(accounts, provider.account) ?? provider.account ?? undefined;
    if (running?.family === family) {
      const view = running.view;
      let handled = true;
      switch (view.state) {
        case "starting":
        case "waiting":
          out.push({ family, state: "signingIn", view });
          break;
        case "signedIn":
          out.push({ family, state: "ready", account: view.account ?? shown, view });
          break;
        case "notInstalled":
          out.push({ family, state: "notInstalled" });
          break;
        case "expired":
        case "failed":
          // Signed in some other way meanwhile: the daemon's ready wins over an old failure.
          if (provider.state === "ready") handled = false;
          else out.push({ family, state: "failed", reason: failureReason(strings, view) });
          break;
        default:
          handled = false;
      }
      if (handled) continue;
    }
    const agent = agentFor(state, family);
    if (agent?.install?.state === "installing") {
      out.push({ family, state: "installing" });
    } else if (provider.state === "ready" || (preferAgentAuth && agent?.auth === "signedIn")) {
      out.push({ family, state: "ready", account: shown });
    } else if (provider.state === "notInstalled" && agent && !agent.install) {
      // Installed is the agents list's (acpmux's discovery, the model picker's list): a listed agent is never
      // offered Install (Leo: "i saw "install" for claude and codex and it was a bit weird since they were
      // already installed").
      out.push({ family, state: "signInRequired" });
    } else {
      out.push({ family, state: provider.state });
    }
  }
  return out;
}

/** The agents step's readiness and its gestures; undefined on a host without it. */
export function useOnboardingReadiness(
  store: OnboardingStore,
  state: ReadinessState | null,
  {
    onInlineSignInChange,
    preferAgentAuth,
  }: {
    onInlineSignInChange?: (active: boolean) => void;
    preferAgentAuth?: boolean;
  } = EMPTY_OPTIONS,
): ProviderReadinessProps | undefined {
  const strings = useSignInStrings();
  const latestState = useRef(state);
  const onInlineChange = useRef(onInlineSignInChange);
  useLayoutEffect(() => {
    latestState.current = state;
    onInlineChange.current = onInlineSignInChange;
  });
  const transport = useMemo<AccountSignInTransport>(
    () => ({
      run: (params: AccountRunParams) => store.runAccountSignIn(params),
      // A host that answers a start without a sign-in: the agent's own Sign In (its terminal tab).
      fallback: (family) => {
        const now = latestState.current;
        const agent = now ? agentFor(now, family) : undefined;
        if (agent) store.call(OPS.signIn, { id: agent.id });
      },
    }),
    [store],
  );
  const signIn = useAccountSignIn(transport);
  const inlineActive = signIn.running != null;
  useEffect(() => {
    onInlineChange.current?.(inlineActive);
  }, [inlineActive]);
  useEffect(() => () => onInlineChange.current?.(false), []);
  const rows = readinessRows(state, signIn.running, strings, preferAgentAuth);
  if (!rows || !state) return undefined;
  const accountFor = (family: AccountFamily) => {
    const account = state.signInReadiness?.providers.find((provider) => provider.family === family)?.account;
    return account && (state.signInAccounts ?? []).some((row) => row.id === account) ? account : null;
  };
  return {
    rows,
    onAction: (family, action) => {
      switch (action) {
        case "install": {
          const agent = agentFor(state, family);
          if (agent) store.call(OPS.install, { id: agent.id });
          return;
        }
        case "signIn":
          return signIn.start(family, accountFor(family));
        case "addAccount":
          return signIn.start(family, null);
        case "tryAgain":
          return signIn.running?.family === family
            ? signIn.start(family, signIn.running.account)
            : signIn.start(family, accountFor(family));
      }
    },
    canInstall: (family) => agentFor(state, family) != null,
    card: signIn.card,
  };
}
