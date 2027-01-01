import { loginTerminal } from "./loginTerminal";
// The model picker's Add account on this Mac (cmux#68911: "doing this sign in process doesn't
// work"): a new Claude or ChatGPT account signs in in place through the daemon's own sign-in
// (`_acpmux/account/sign_in {family, name}`, server/account_sign_in.rs), the one Settings > Accounts
// and onboarding run, never a bare route nobody signed in to. The daemon lists the account only once
// its sign-in finished, so a cancelled or refused one leaves nothing behind. One click starts it;
// that click's gesture lets the start open the provider's page beside the chat
// (AgentPaneTransport `signInPageCredit`), and the shared DeviceSignInCard shows the code. The code
// lives in the card's state only (useAccountSignIn.ts): this transport never keeps or logs it.
import {
  ACCOUNT_ACTIONS,
  parseSignInStart,
  type AccountRunParams,
  type AccountRunResult,
  type SignInFinishWire,
  type SignInStartWire,
} from "../../pages/shared/signIn/accountSignIn";
import type { AccountSignInTransport } from "../../pages/shared/signIn/useAccountSignIn";
import { autoSignIn } from "./cloudAgentLogin";

/// The families this Mac's daemon adds an account of by signing it in (account_sign_in.rs `agent_of`).
export const IN_PLACE_FAMILIES = ["claude", "codex", "antigravity"] as const;
export type InPlaceFamily = (typeof IN_PLACE_FAMILIES)[number];

export function signsInInPlace(family: string): family is InPlaceFamily {
  return (IN_PLACE_FAMILIES as readonly string[]).includes(family);
}

/// The families `localAccountSignIn` starts via `_acpmux/account/sign_in` on this Mac.
export const LOCAL_SIGN_IN_FAMILIES = IN_PLACE_FAMILIES;
export type LocalSignInFamily = InPlaceFamily;

function isLocalSignInFamily(family: string): family is LocalSignInFamily {
  return (LOCAL_SIGN_IN_FAMILIES as readonly string[]).includes(family);
}

/// The acpmux calls the transport makes (AcpmuxDirectClient's, with no chat named: an account here is
/// this Mac's, whatever chat the menu opened from).
export type LocalSignInClient = {
  accountSignInStart(
    family: LocalSignInFamily,
    sessionId?: string,
    name?: string,
    flow?: "browser" | "device",
  ): Promise<unknown>;
  accountSignInFinish(loginId: string, sessionId?: string, code?: string): Promise<unknown>;
  accountSignInCancel(loginId: string, sessionId?: string): Promise<unknown>;
};

type Options = {
  client: () => LocalSignInClient | undefined;
  /// Optional session id for owner-forwarded sign-in on a remote peer / Cloud V3 home.
  sessionId?: () => string | undefined;
  /// Optional sign-in flow preference (e.g. `"browser"` for in-app Chromium OAuth capture).
  flow?: "browser" | "device";
  /// Opens an automatic localhost-callback approval page in a Chromium tab bound to the chat's
  /// machine (`cmux-chat-machine`). Returns false when unavailable so the caller falls back cleanly.
  openOnMachine?: (url: string) => Promise<boolean>;
  /// Opens the provider's page beside the chat (the start that took the click may open it).
  openURL(url: string): void;
  /// A finished sign-in: acpmux checks the harnesses again and the model list reads again.
  onSignedIn?(): void;
};

/// A refusal meaning this daemon has no in-place sign-in: the dialog keeps its older way (a route).
function methodMissing(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  return code === -32601 || code === "transport.method_refused";
}

/// The page a start opens: Claude's automatic page when the card waits for an approval there
/// (its redirect is this Mac's localhost, where Claude's own listener runs), else the start's page.
export function pageToOpen(reply: unknown): string | undefined {
  const started = parseSignInStart(reply);
  if (!started) return undefined;
  if ((reply as SignInStartWire).opensItself === true) return undefined;
  if (started.way.kind === "approve") return autoSignIn((reply as SignInStartWire).autoUrl)?.url ?? started.url;
  return started.url;
}

function withoutAutoCallback(reply: SignInStartWire): SignInStartWire {
  const { autoUrl: _autoUrl, callbackPort: _callbackPort, ...rest } = reply;
  return rest;
}

export function localAccountSignIn({
  client,
  sessionId,
  flow,
  openOnMachine,
  openURL,
  onSignedIn,
}: Options): AccountSignInTransport {
  let codexBrowserUnavailable = false;
  const call = async (step: (live: LocalSignInClient) => Promise<unknown>) => {
    const live = client();
    if (!live) return { ok: false as const, error: { reason: "other" } };
    try {
      return { ok: true as const, reply: await step(live) };
    } catch (error) {
      return methodMissing(error) ? { ok: "missing" as const } : { ok: false as const, error };
    }
  };
  return {
    async run(params: AccountRunParams): Promise<AccountRunResult> {
      const sid = sessionId?.();
      switch (params.action) {
        case ACCOUNT_ACTIONS.start: {
          const family = params.family;
          if (!family || !isLocalSignInFamily(family) || params.account)
            return { ok: false, error: { reason: "unsupported" } };
          const requestedFlow = params.flow ?? flow;
          const askedFlow =
            family === "codex" && requestedFlow === "browser" && codexBrowserUnavailable ? "device" : requestedFlow;
          const step = await call((live) => live.accountSignInStart(family, sid, params.name, askedFlow));
          if (step.ok === false) return step;
          // An older daemon: no sign-in, so the dialog adds the route as it did before.
          if (step.ok === "missing") return { ok: true, value: {} };
          let reply = step.reply as SignInStartWire;
          const started = parseSignInStart(reply);
          const auto = started?.way.kind === "approve" ? autoSignIn(reply.autoUrl) : undefined;
          if (auto && reply.opensItself !== true && openOnMachine) {
            const opened = await openOnMachine(auto.url);
            if (opened) return { ok: true, value: { signIn: reply } };
            // Codex's browser flow has no manual paste page, and this click's gesture was already
            // spent on the browser start. Cancel it, remember to choose device code before spending
            // the next click, and return an error rather than returning the cancelled browser login.
            if (family === "codex" && askedFlow === "browser" && reply.url === reply.autoUrl) {
              if (reply.loginId) await call((live) => live.accountSignInCancel(reply.loginId, sid));
              codexBrowserUnavailable = true;
              return { ok: false, error: { reason: "other" } };
            }
            reply = withoutAutoCallback(reply);
            const manual = pageToOpen(reply);
            if (manual) openURL(manual);
            return { ok: true, value: { signIn: reply } };
          }
          const page = pageToOpen(reply);
          if (page) openURL(page);
          return { ok: true, value: { signIn: reply } };
        }
        case ACCOUNT_ACTIONS.finish: {
          const loginId = params.loginId;
          if (!loginId) return { ok: false, error: { reason: "unknown_login" } };
          const step = await call((live) => live.accountSignInFinish(loginId, sid, params.code));
          if (step.ok === false) return step;
          if (step.ok === "missing") return { ok: false, error: { reason: "unsupported" } };
          const finished = step.reply as SignInFinishWire;
          if (finished?.signedIn) onSignedIn?.();
          return { ok: true, value: { finished } };
        }
        case ACCOUNT_ACTIONS.cancel: {
          const loginId = params.loginId;
          if (loginId) await call((live) => live.accountSignInCancel(loginId, sid));
          return { ok: true, value: {} };
        }
        default:
          return { ok: false, error: { reason: "unsupported" } };
      }
    },
  };
}

/// The login command acpmux names for `key` (a harness id, or a family whose harness the catalog
/// has: "antigravity" is `agy`'s), from its harness health rows (`login`: the account home's own
/// when it has one). Known CLI families can start while discovery is loading. An installed ACP
/// harness none of those name (an ACP Registry agent) signs in through its own ACP sign-in,
/// `cmux harness login <id>`, as acpmux's own sign-in recovery says, never "no login".
export function loginFor(
  rows: readonly unknown[],
  catalog: readonly {
    id: string;
    family?: string;
    kind?: string;
    notInstalled?: boolean;
    endpoint?: boolean;
    auth?: { login?: string };
  }[],
  key: string,
): string | undefined {
  return knownLoginFor(rows, catalog, key) ?? acpLoginFor(catalog, key);
}

const PLAIN_HARNESS_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

function rowLoginFor(rows: readonly unknown[], id: string): string | undefined {
  for (let i = 0; i < rows.length; i += 1) {
    const candidate = rows[i] as { id?: unknown; login?: unknown } | null;
    if (candidate?.id === id) {
      return typeof candidate.login === "string" && candidate.login.trim() ? candidate.login.trim() : undefined;
    }
  }
  return undefined;
}

function knownLoginFor(rows: readonly unknown[], catalog: Parameters<typeof loginFor>[1], key: string) {
  const directRowLogin = rowLoginFor(rows, key);
  if (directRowLogin) return directRowLogin;
  let directEntry: Parameters<typeof loginFor>[1][number] | undefined;
  let fallbackCatalogLogin: string | undefined;
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (entry.id === key && !directEntry) directEntry = entry;
    if (entry.id !== key && entry.family !== key) continue;
    if (entry.id !== key) {
      const famRowLogin = rowLoginFor(rows, entry.id);
      if (famRowLogin) return famRowLogin;
    }
    if (!fallbackCatalogLogin) {
      const login = entry.auth?.login?.trim();
      if (login) fallbackCatalogLogin = login;
    }
  }
  const directCatalogLogin = directEntry?.auth?.login?.trim();
  if (directCatalogLogin) return directCatalogLogin;
  if (fallbackCatalogLogin) return fallbackCatalogLogin;
  // The picker can open before the first health snapshot arrives.
  if (key === "copilot" || key === "github-copilot-cli") return `cmux harness login ${key}`;
  if (directEntry?.family && directEntry.family !== key) return undefined;
  return terminalLogins.get(key);
}

/// `cmux harness login <id>` for the installed ACP harness `key`, which acpmux signs in with that
/// harness's own ACP sign-in method. Not for a profile of another agent's family (`claude-sr2`, an
/// OpenCode provider alias): as above, it needs its own login route.
function acpLoginFor(catalog: Parameters<typeof loginFor>[1], key: string): string | undefined {
  let entry: Parameters<typeof loginFor>[1][number] | undefined;
  for (let i = 0; i < catalog.length; i += 1) {
    if (catalog[i]!.id === key) {
      entry = catalog[i];
      break;
    }
  }
  // acpmux names a kind only off ACP, its default (`claude-stdio`, `terminal`, a router).
  const acp = entry?.kind === undefined || entry.kind === "acp";
  if (!entry || !acp || entry.notInstalled || entry.endpoint) return undefined;
  if (entry.family && entry.family !== key) return undefined;
  // A plain id only: it goes into a shell command line.
  return PLAIN_HARNESS_ID_RE.test(key) ? `cmux harness login ${key}` : undefined;
}

// Only known catalog ids may start a command before the daemon answers.
// Custom profiles and OpenCode provider aliases need their own login route.
const terminalLogins = new Map([
  ["antigravity", "agy acp --login"],
  ["grok", "grok login --device-auth"],
  ["gemini", "gemini"],
  ["pi", "pi-acp --terminal-login"],
  ["opencode", "opencode auth login"],
  ["opencode-v2", "opencode2 auth login"],
  // This profile is distinct from the native Copilot CLI.
  ["github-copilot", "opencode auth login --provider github-copilot"],
  // The OpenRouter runner requires the local connection key even when using OpenCode.
  ["openrouter", "cmux openrouter login"],
  ["cursor", "cursor-agent login"],
  ["kiro", "kiro-cli login"],
  // Starts Ollama when it is not running, then runs its own `ollama signin`.
  ["ollama", "cmux acp ollama-agent login"],
  ["openclaw", "openclaw onboard"],
  ["hermes", "hermes model"],
  ["omp", "omp login"],
  // Droid has no login subcommand: its own TUI signs in on first run (the ACP Registry's
  // `factory-droid` runs `droid`).
  ["factory-droid", "droid"],
  ["kimi-code", "cmux harness login kimi-code"],
  ["qwen-code", "cmux harness login qwen-code"],
  ["droid", "droid"],
  ["muse", "muse login"],
  ["muse-code", "muse login"],
  ["deepseek", "dsh web --port 0"],
  ["prime", "prime-agent"],
]);

/// Spend the click on tab.open immediately. Only the host accepting the tab
/// closes the form. Returning to the chat triggers the normal auth refresh.
export async function openAccountLogin(
  rows: Parameters<typeof loginFor>[0],
  catalog: Parameters<typeof loginFor>[1],
  family: string,
  cwd: string | undefined,
  native: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): Promise<"opened" | "none" | "refused"> {
  const text = loginFor(rows, catalog, family);
  if (!text) return "none";
  try {
    await native("tab.open", loginTerminal(text, cwd));
    return "opened";
  } catch {
    return "refused";
  }
}
