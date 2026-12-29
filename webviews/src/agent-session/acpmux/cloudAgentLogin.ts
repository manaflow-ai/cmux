import { agentKey } from "../shared/agentKey";
import { type ChatPlace, chatMachine } from "./chatMachine";
import type { AcpmuxDirectClient } from "./direct";
import type { AccountSignInTransport } from "../../pages/shared/signIn/useAccountSignIn";

// A Cloud chat's turn that failed because its machine's agent is not signed in runs that agent's own
// login ON the machine (acpmux `_acpmux/agent_login/*`), never a copy of this Mac's (Leo 2026-11-01,
// on the one-click sign-in: "yes those are important"). CloudSignIn.tsx drives it; this module is its wire and rules.

/// The harnesses whose login acpmux runs on the machine. Gemini CLI signs in there with an API key
/// only (saved to its `.gemini/.env`); the Grok CLI with its device flow only (`grok login
/// --device-auth`: a page and a code, like Codex), its key coming from the person's vault; Cursor
/// with its sign-in page only (Leo 2026-11-10: "if somebody has a ChatGPT subscription or a Cursor
/// subscription"); OpenCode (Zen and Go) with the key from opencode.ai/auth only (Leo: "or an
/// OpenCode subscription and they're using one of OpenCode's models").
export type LoginAgent = "claude" | "codex" | "gemini" | "antigravity" | "grok" | "cursor" | "opencode";

/// The agents ``cloudAgentLogin`` offers a sign-in for.
export const LOGIN_AGENTS: readonly LoginAgent[] = [
  "claude",
  "codex",
  "gemini",
  "antigravity",
  "grok",
  "cursor",
  "opencode",
];

function isAsciiWord(code: number): boolean {
  return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code === 95;
}

function harnessLeaf(harness: string | undefined): string | undefined {
  if (harness === undefined) return undefined;
  const slash = harness.lastIndexOf("/");
  return slash < 0 ? harness : harness.slice(slash + 1);
}

function parseSignInURL(raw: unknown): URL | undefined {
  if (typeof raw !== "string" || raw.length < 15) return undefined;
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return undefined;
  }
  if (url.protocol !== "https:" || url.username || url.password || url.port) return undefined;
  return SIGN_IN_HOSTS.has(url.hostname) ? url : undefined;
}

function singleRedirectUri(url: URL): string | undefined {
  const search = url.search;
  if (search.length <= 1) return undefined;
  const len = search.length;
  let found: string | undefined;
  let pos = 1;
  while (pos <= len) {
    let segEnd = search.indexOf("&", pos);
    if (segEnd < 0) segEnd = len;
    if (segEnd > pos) {
      let eq = search.indexOf("=", pos);
      if (eq < 0 || eq > segEnd) eq = segEnd;
      const keyLen = eq - pos;
      for (let i = pos; i < eq; i += 1) {
        const c = search.charCodeAt(i);
        if (c === 37 || c === 43) {
          const all = url.searchParams.getAll("redirect_uri");
          return all.length === 1 ? all[0] : undefined;
        }
      }
      if (keyLen === 12 && search.startsWith("redirect_uri", pos)) {
        if (found !== undefined) return undefined;
        const valStart = eq < segEnd ? eq + 1 : segEnd;
        const rawVal = search.slice(valStart, segEnd);
        if (rawVal.indexOf("+") >= 0) {
          const all = url.searchParams.getAll("redirect_uri");
          return all.length === 1 ? all[0] : undefined;
        }
        if (rawVal.indexOf("%") >= 0) {
          try {
            found = decodeURIComponent(rawVal);
          } catch {
            const all = url.searchParams.getAll("redirect_uri");
            return all.length === 1 ? all[0] : undefined;
          }
        } else {
          found = rawVal;
        }
      }
    }
    pos = segEnd + 1;
  }
  return found;
}

function parseAutoRedirectPort(redirect: string): number {
  let isLocalhost: boolean;
  if (redirect.startsWith("http://localhost:")) isLocalhost = true;
  else if (redirect.startsWith("http://127.0.0.1:")) isLocalhost = false;
  else return 0;
  const len = redirect.length;
  let i = 17;
  if (i >= len) return 0;
  const first = redirect.charCodeAt(i);
  if (first < 49 || first > 57) return 0;
  let port = first - 48;
  i += 1;
  let digits = 1;
  while (i < len && digits < 5) {
    const c = redirect.charCodeAt(i);
    if (c < 48 || c > 57) break;
    port = port * 10 + (c - 48);
    i += 1;
    digits += 1;
  }
  if (port < 1 || port > 65535) return 0;
  const tailLen = len - i;
  if (isLocalhost) {
    return (tailLen === 9 && redirect.startsWith("/callback", i)) ||
      (tailLen === 15 && redirect.startsWith("/oauth2callback", i))
      ? port
      : 0;
  }
  return tailLen === 14 && redirect.startsWith("/auth/callback", i) ? port : 0;
}

/// `value` as a ``LoginAgent``; else undefined.
export function loginAgent(value: string | undefined): LoginAgent | undefined {
  switch (value) {
    case "claude":
    case "codex":
    case "gemini":
    case "antigravity":
    case "grok":
    case "cursor":
    case "opencode":
      return value;
    default:
      return undefined;
  }
}

/// Harnesses that sign in with another agent's login on a Cloud machine.
const SIGNS_IN_AS: Readonly<Record<string, LoginAgent>> = {};

/// The ``LoginAgent`` whose login a harness id's chat uses (its own or ``SIGNS_IN_AS``), else undefined.
export function harnessLoginAgent(id: string | undefined): LoginAgent | undefined {
  const direct = loginAgent(id);
  if (direct !== undefined) return direct;
  const key = agentKey(id);
  return loginAgent(key) ?? (key !== undefined && Object.hasOwn(SIGNS_IN_AS, key) ? SIGNS_IN_AS[key] : undefined);
}

/// Whether the agent's own sign-in page runs on the machine (`_acpmux/agent_login/start`): every
/// agent but OpenCode, which takes a key only.
export function signsInByPage(agent: LoginAgent): boolean {
  return agent !== "opencode";
}

/// The page that makes `agent`'s API key, linked beside its key field. A fixed page this app names,
/// so not checked by ``SIGN_IN_HOSTS``.
export const KEY_PAGE: Partial<Record<LoginAgent, string>> = { opencode: "https://opencode.ai/auth" };

/// Whether an OpenCode chat on `model` signs in with the card's saved key: only Zen/Go models
/// (`opencode/...`, `opencode-go/...`); another provider's (`anthropic/...`) needs its own login.
/// An unknown model keeps the card.
function opencodeKeyServes(model: string | undefined): boolean {
  if (model === undefined) return true;
  const slash = model.indexOf("/");
  if (slash < 0) return true;
  return (slash === 8 && model.startsWith("opencode")) || (slash === 11 && model.startsWith("opencode-go"));
}

/// Whether the agent takes an API key saved on the machine (`_acpmux/agent_login/api_key`): all but
/// Grok (`XAI_API_KEY` from the person's vault) and Cursor (Cloud secret `CURSOR_API_KEY`; acpmux
/// `agent_login` refuses one here).
export function takesApiKey(agent: LoginAgent): boolean {
  return agent !== "grok" && agent !== "cursor";
}

/// `_acpmux/agent_login/start`'s answer: page to open, Codex's device code, whether the page gives a
/// code to paste back (Claude), and when the login lapses. `autoUrl` is Claude's automatic page: its
/// approve goes straight to Claude's listener on the machine (`http://localhost:<callbackPort>/callback`),
/// so opened in a tab whose localhost is that machine, no code is pasted.
export type LoginStart = {
  loginId: string;
  url: string;
  autoUrl?: string;
  callbackPort?: number;
  userCode?: string;
  needsCode: boolean;
  expiresAtMs?: number;
};

/// Why a login step failed, as the card words it (acpmux `data.reason`; else `failed`).
export type LoginFailure =
  | "bad_code"
  | "expired"
  | "shared_machine"
  | "cli_missing"
  | "busy"
  | "remote_refused"
  | "unknown_session"
  | "unsupported"
  | "no_gateway"
  | "device_auth_off"
  | "denied"
  | "failed";

/// Whether a sign-in failure's text says the machine's team has cmux's gateway (acpmux
/// `claude_auth::GATEWAY_OFFER`): the card then offers it (``CloudSignIn/gateway``).
export function offersGateway(message: string | undefined): boolean {
  if (message === undefined || message.length < 18) return false;
  let idx = message.indexOf("Use cmux");
  while (idx >= 0) {
    const end = idx + 18;
    if (end <= message.length) {
      const apo = message.charCodeAt(idx + 8);
      if (
        (apo === 39 || apo === 8217) &&
        (idx === 0 || !isAsciiWord(message.charCodeAt(idx - 1))) &&
        message.startsWith("s gateway", idx + 9) &&
        (end === message.length || !isAsciiWord(message.charCodeAt(end)))
      ) {
        return true;
      }
    }
    idx = message.indexOf("Use cmux", idx + 1);
  }
  return false;
}

/// The agents cmux's gateway runs (image `agent-auth.sh` team mode).
export function usesGateway(agent: LoginAgent): boolean {
  return agent === "claude" || agent === "codex";
}

/// Hosts a sign-in page may be on. The machine's CLI names the page but it opens on this Mac, so
/// only the provider's own hosts, over https.
export const SIGN_IN_HOSTS: ReadonlySet<string> = new Set([
  "claude.com",
  "claude.ai",
  "platform.claude.com",
  "console.anthropic.com",
  "auth.anthropic.com",
  "auth.openai.com",
  "accounts.google.com",
  "accounts.x.ai",
  "auth.x.ai",
  "cursor.com",
]);

/// `raw` as a URL the card may open: https, no user info, on ``SIGN_IN_HOSTS``; else undefined.
export function signInURL(raw: unknown): string | undefined {
  const url = parseSignInURL(raw);
  return url ? url.toString() : undefined;
}

/// `browser.openIn`'s browser for Claude's automatic page: a Chromium tab whose localhost is the
/// chat's machine (AgentPaneSignInPage.swift).
export const SIGN_IN_ON_MACHINE = "cmux-chat-machine";

/// `raw` as Claude's automatic page (``LoginStart/autoUrl``): a ``signInURL`` with one `redirect_uri`
/// exactly `http://localhost:<port>/callback`, plus that port; else undefined. acpmux
/// (`agent_login::parse::auto_url`) and the host check the same.
export function autoSignIn(raw: unknown): { url: string; port: number } | undefined {
  const parsed = parseSignInURL(raw);
  if (!parsed) return undefined;
  const redirect = singleRedirectUri(parsed);
  if (redirect === undefined) return undefined;
  // Claude and Google: localhost; Codex (Sign in with ChatGPT): 127.0.0.1 and /auth/callback.
  const port = parseAutoRedirectPort(redirect);
  return port > 0 ? { url: parsed.toString(), port } : undefined;
}

/// The reason a login step's refusal names (`data.reason`), as the card's failure.
export function loginFailure(error: unknown): LoginFailure {
  if (methodMissing(error)) return "unsupported";
  const reason = (error as { reason?: unknown } | null)?.reason;
  switch (reason) {
    case "bad_code":
    case "expired":
    case "shared_machine":
    case "cli_missing":
    case "busy":
    case "remote_refused":
    case "unknown_session":
    case "no_gateway":
    // Codex's device flow: off for the ChatGPT account or workspace, or declined on its page.
    case "device_auth_off":
    case "denied":
      return reason;
    // The card's login is gone (acpmux restarted or it lapsed): start again.
    case "unknown_login":
      return "expired";
    case "unsupported_agent":
    case "unsupported":
      return "unsupported";
    default:
      return "failed";
  }
}

/// A daemon or host without the method: the sign-in is not offered.
function methodMissing(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  // acpmux's unknown method, the host's allowlist, or a remote chat's wire without the relay.
  return code === -32601 || code === "transport.method_refused" || code === "remote.unsupported";
}

function startOf(reply: unknown): LoginStart | undefined {
  if (!reply || typeof reply !== "object") return undefined;
  const value = reply as Record<string, unknown>;
  if (typeof value.loginId !== "string" || !value.loginId) return undefined;
  const url = signInURL(value.url);
  if (!url) return undefined;
  const auto = autoSignIn(value.autoUrl);
  const start: LoginStart = {
    loginId: value.loginId,
    url,
    needsCode: value.needsCode === true,
  };
  // Only when acpmux named the same port as the page's redirect.
  if (auto && value.callbackPort === auto.port) {
    start.autoUrl = auto.url;
    start.callbackPort = auto.port;
  }
  if (typeof value.userCode === "string" && value.userCode) start.userCode = value.userCode;
  if (typeof value.expiresAtMs === "number") start.expiresAtMs = value.expiresAtMs;
  return start;
}

type LoginClient = Pick<
  AcpmuxDirectClient,
  | "selectedSession"
  | "resendPrompt"
  | "send"
  | "agentLoginStart"
  | "agentLoginFinish"
  | "agentLoginApiKey"
  | "agentLoginCancel"
>;

/// What the card calls. Every step that resends the failed prompt takes the click's gesture first
/// (`reserve`, in the click handler); none sends without one.
export type CloudSignIn = {
  agent: LoginAgent;
  /// Starts the login on the machine. Throws a ``LoginFailure`` (as `{failure}`).
  start(): Promise<LoginStart>;
  /// Opens the sign-in page in a cmux browser tab. Right after `start` it needs no click: the host lets
  /// the start from the Sign in click open its provider page once (AgentPaneSignInPage.swift). Later opens
  /// spend their own click's gesture.
  open(url: string): void;
  /// Opens Claude's automatic page (``LoginStart/autoUrl``) in a Chromium tab whose localhost is the
  /// chat's machine, in the person's own browser store: the approve's redirect reaches Claude's listener
  /// there. Like ``open`` it may spend the Sign in click's page credit. False when the host cannot (WebKit
  /// default, no remote localhost, older host): the card then opens ``LoginStart/url`` for a paste.
  openOnMachine(url: string): Promise<boolean>;
  /// Finishes the login (Claude's pasted code; Codex, and Claude after an automatic page, wait for the
  /// approval). True when signed in.
  finish(loginId: string, code?: string): Promise<boolean>;
  /// Saves an API key for the agent on the machine. True when saved.
  apiKey(key: string): Promise<boolean>;
  /// Runs the agent on cmux's gateway (the team's account, as `cr use team`) instead of its own sign-in:
  /// acpmux's `start` with `<agent>@gateway`, which first checks the team has it. True when switched.
  /// Throws a ``LoginFailure`` (`no_gateway` when none).
  gateway(): Promise<boolean>;
  /// Stops a login the card started.
  cancel(loginId: string): void;
  /// Reserves the current click's gesture for one resend of the failed prompt. Call inside the click
  /// handler; the promise holds the ticket (undefined when the host gave none).
  reserve(): Promise<ResendTicket | undefined>;
  /// Resends the failed prompt under `ticket`; does nothing without one, or once `wanted` says the card
  /// has gone (rechecked after attachments load).
  resend(rowId: string, prompt: string, ticket: ResendTicket | undefined, wanted?: () => boolean): Promise<void>;
  /// GitHub's sign-in on the same machine (cloudGitHubSignIn.ts) for a chat elsewhere: offered beside
  /// the agent's own, drawn by the shared DeviceSignInCard.
  github?: AccountSignInTransport;
};

export type ResendTicket = { promptId: string; ticket: string };

/// A failure the card can word.
export class LoginStepError extends Error {
  constructor(readonly failure: LoginFailure) {
    super(failure);
  }
}

/// What ``cloudAgentLogin`` and ``localApiKeyLogin`` take.
type LoginOptions = {
  connected: boolean;
  machineID: string | undefined;
  /// The chat runs on another machine than this Mac (chatMachine.ts): Cloud or the person's own (a
  /// peer, or the machine the app's wire reaches). Its agent signs in there, as a Cloud chat's does.
  elsewhere?: boolean;
  sessionId: string | undefined;
  harness: string | undefined;
  /// The chat's model (`provider/model` for OpenCode), when known.
  model?: string;
  supported: boolean;
  /// A new chat with no session whose machine signs its agent in there anyway (hq#11225;
  /// ``AcpmuxDirectClient/supportsMachineLogin``): each step names no chat and runs on that machine.
  /// Retry then starts the chat signed in.
  machineLogin?: boolean;
  gesture: (intent: Record<string, unknown>) => Promise<string | undefined>;
  openURL: (url: string) => void;
  /// The host's machine-bound open (``CloudSignIn/openOnMachine``); true when it opened.
  openOnMachine?: (url: string) => Promise<boolean>;
  isCurrent: (sessionId: string) => boolean;
  currentClient: () => LoginClient | undefined;
};

/// The sign-in a failure offers for a chat on another machine, Cloud or the person's own (Leo
/// 2026-11-14: "and how are the ergonomics of cmux remote tho esp in the gui?"; an own machine's chat
/// opened a terminal with the login command instead). Undefined for a chat not connected, on this
/// Mac, not one of ``LOGIN_AGENTS``, or on an acpmux not advertising `agent_login`. Each step names the
/// chat, so acpmux runs it on the chat's machine.
export function cloudAgentLogin(options: LoginOptions): CloudSignIn | undefined {
  return options.machineID || options.elsewhere ? agentLogin(options) : undefined;
}

/// ``LoginOptions/supported``: whether the chat's machine (``chatMachine``) runs its agent's own
/// login. The page's acpmux forwards a peer chat's steps to that peer, so it must list `agent_login`
/// itself (`direct`); a peer chat also needs the peer to list it (`peerAgentLogin`, its `agentLogin`
/// in `_acpmux/status`), else the first click fails. A chat on this Mac or the app's wire machine runs
/// on the page's acpmux. A peer the status does not describe (too old to report `agentLogin`) keeps
/// the page's own answer.
export function agentLoginSupported(
  direct: boolean,
  summary: Parameters<typeof chatMachine>[0],
  peerKinds: Parameters<typeof chatMachine>[2],
  place: ChatPlace | undefined,
  peerAgentLogin: Readonly<Record<string, boolean>> | undefined,
): boolean {
  if (!direct) return false;
  const peer = summary?.peer;
  if (chatMachine(summary, undefined, peerKinds, place).kind === "local" || !peer) return true;
  return peerAgentLogin?.[peer] ?? true;
}

/// API-key login for a chat on this Mac whose built-in Claude Code or Codex is not signed in (Leo
/// 2026-10-26: "if user picks a model they don't have api key, we offer them to add credits or add
/// their own api key"). acpmux saves the key where the CLI reads it (Claude's `settings.json`
/// `env.ANTHROPIC_API_KEY`, `codex login --with-api-key`) and restarts the chat. Only built-in
/// `claude` and `codex`: a route (`claude-cr`, `claude-sr`) sets its own key and endpoint, which a
/// saved key would not reach. Undefined for a chat on another machine (``cloudAgentLogin``'s card).
export function localApiKeyLogin(options: LoginOptions): CloudSignIn | undefined {
  const harness = harnessLeaf(options.harness);
  if (options.machineID || options.elsewhere || (harness !== "claude" && harness !== "codex")) return undefined;
  return agentLogin(options);
}

/// The in-place sign-in for an agent on this Mac (Leo, 2026-11-22: "we likewise want gh auth or
/// device stuff to be much more convienient ui/ux wise ... this is simply logins, done righr."): the
/// signed-out notice's Log In and a start refused for sign-in run the agent's own login here
/// (`_acpmux/agent_login/*`) in the card instead of a terminal tab. Undefined for a chat elsewhere
/// (``cloudAgentLogin``'s) and wherever ``agentLogin`` is: a daemon without `agent_login` (or, with no
/// chat, `agent_login_machine`) keeps the terminal login. Only built-in `claude` and `codex`, as
/// ``localApiKeyLogin``: a route (`claude-cr`, `claude-sr`) signs in its own way.
export function localAgentLogin(options: LoginOptions): CloudSignIn | undefined {
  const harness = harnessLeaf(options.harness);
  if (options.machineID || options.elsewhere || (harness !== "claude" && harness !== "codex")) return undefined;
  return agentLogin(options);
}

/// What a start refused for sign-in offers (App.tsx's SwitchNotice props): a start on another
/// machine takes that machine's card (``cloudAgentLogin``), never a login on this Mac; one here takes
/// the in-place card (``localAgentLogin``) when there is one. The terminal login (`runsLogin`) stays
/// the fallback either way (SwitchNotice's ``signInRoute`` picks).
export function refusedStartSignIn(options: {
  startsElsewhere: boolean;
  elsewhereCard: CloudSignIn | undefined;
  localCard: CloudSignIn | undefined;
  loginCommand: string | undefined;
}): { agentSignIn?: CloudSignIn; runsLogin: boolean } {
  const card = options.startsElsewhere ? options.elsewhereCard : options.localCard;
  const runsLogin = !options.startsElsewhere && options.loginCommand !== undefined;
  return card ? { agentSignIn: card, runsLogin } : { runsLogin };
}

/// Whether `command`, run in a terminal on a Cloud machine, can finish while the browser is on the
/// person's Mac: Claude Code's login (`claude /login`, `claude auth login`) shows a code to paste back,
/// and `--device-auth` shows a code to type. Codex's plain `codex login` (harnesses/codex.toml
/// `auth.login`) waits for a redirect to the machine's `localhost:1455`, which the Mac's browser
/// cannot reach, so it is not offered. Leading `VAR=value` words (`CODEX_HOME=…`, harness_health) are
/// skipped.
export function signsInRemotely(command: string): boolean {
  if (command.indexOf("claude") < 0 && command.indexOf("--device-auth") < 0) return false;
  const words = command.trim().split(/\s+/);
  const program = words.find((word) => !/^[A-Za-z_][A-Za-z0-9_]*=/.test(word));
  if (program === undefined) return false;
  return harnessLeaf(program) === "claude" || words.includes("--device-auth");
}

/// Whether a failed turn's Sign in again runs the agent's login command in a terminal (opens on the
/// chat's machine): only where the card has no in-place sign-in. A chat on this Mac or an own machine
/// keeps it. A Cloud chat gets it only when its acpmux runs no `agent_login` (machine built before
/// `agent-login-v1`); never on a team Cloud machine, which takes no personal login; and only for a
/// login that finishes from another computer's browser (``signsInRemotely``). `onCloud`: the chat's
/// machine is a Cloud one.
export function terminalSignIn(options: {
  connected: boolean;
  loginCommand: string | undefined;
  card: CloudSignIn | undefined;
  onCloud: boolean;
  machineSignsIn: boolean;
  teamMachine: boolean;
}): { runs: boolean; onCloud: boolean } {
  const runs =
    options.connected &&
    options.loginCommand !== undefined &&
    options.card === undefined &&
    (!options.onCloud ||
      (!options.machineSignsIn && !options.teamMachine && signsInRemotely(options.loginCommand ?? "")));
  return { runs, onCloud: runs && options.onCloud };
}

/// The agent's own login on the chat's machine, or undefined for a chat not connected, not one of
/// ``LOGIN_AGENTS``, or on an acpmux not advertising `agent_login`.
function agentLogin(options: LoginOptions): CloudSignIn | undefined {
  const { connected, sessionId, harness, supported, gesture, openURL, openOnMachine, isCurrent, currentClient } =
    options;
  const leaf = harnessLeaf(harness);
  const agent = harnessLoginAgent(leaf);
  // A new chat's sign-in has no chat to name and no prompt to resend.
  const machine = !sessionId && options.machineLogin === true;
  if (!connected || !(sessionId || machine) || !supported || !agent) return undefined;
  // OpenCode: only the `opencode` harness (`opencode-v2` is its own) on a Zen or Go model.
  if (agent === "opencode" && (leaf !== "opencode" || !opencodeKeyServes(options.model))) return undefined;
  // A chat's card works only while the pane shows its chat.
  const current = () => (sessionId ? isCurrent(sessionId) : true);
  const client = () => {
    const live = currentClient();
    if (!live || !current()) throw new LoginStepError("failed");
    return live;
  };
  const step = async <T>(run: () => Promise<T>): Promise<T> => {
    try {
      return await run();
    } catch (error) {
      if (error instanceof LoginStepError) throw error;
      throw new LoginStepError(loginFailure(error));
    }
  };
  return {
    agent,
    start: () =>
      step(async () => {
        // Every call names the chat, so acpmux forwards it to the chat's machine.
        const reply = await client().agentLoginStart(agent, sessionId);
        const started = startOf(reply);
        if (!started) {
          // A page this Mac will not open: stop the login acpmux started.
          const loginId = (reply as { loginId?: unknown } | undefined)?.loginId;
          if (typeof loginId === "string" && loginId)
            void currentClient()
              ?.agentLoginCancel(loginId, sessionId)
              .catch(() => undefined);
          throw new LoginStepError("failed");
        }
        return started;
      }),
    open: (url) => {
      // Only an allowed-host sign-in page or this agent's exact key page.
      const safe = signInURL(url) ?? (url === KEY_PAGE[agent] ? url : undefined);
      if (safe) openURL(safe);
    },
    openOnMachine: async (url) => {
      const auto = autoSignIn(url);
      if (!auto || !openOnMachine) return false;
      return openOnMachine(auto.url).catch(() => false);
    },
    finish: (loginId, code) =>
      step(async () => {
        const reply = (await client().agentLoginFinish(loginId, sessionId, code)) as { signedIn?: unknown } | undefined;
        return reply?.signedIn === true;
      }),
    apiKey: (key) =>
      step(async () => {
        const reply = (await client().agentLoginApiKey(agent, sessionId, key)) as { saved?: unknown } | undefined;
        return reply?.saved === true;
      }),
    gateway: () =>
      step(async () => {
        if (!usesGateway(agent)) throw new LoginStepError("unsupported");
        const reply = (await client().agentLoginStart(`${agent}@gateway`, sessionId)) as
          | { gateway?: unknown }
          | undefined;
        return reply?.gateway === true;
      }),
    cancel: (loginId) => {
      void currentClient()
        ?.agentLoginCancel(loginId, sessionId)
        .catch(() => undefined);
    },
    reserve: () => {
      const promptId = crypto.randomUUID();
      return gesture({ method: "session/prompt", params: { promptId } }).then(
        (ticket) => (ticket ? { promptId, ticket } : undefined),
        () => undefined,
      );
    },
    resend: async (rowId, prompt, ticket, wanted = () => true) => {
      // No send without the person's click.
      if (!ticket) return;
      // A new chat's card resends nothing: its Retry starts the chat.
      const sender = currentClient();
      if (!sessionId || !sender || !isCurrent(sessionId) || !wanted()) return;
      const draft = await sender.resendPrompt(rowId, prompt);
      if (!wanted() || !isCurrent(sessionId) || currentClient() !== sender) return;
      await sender.send(draft.input, draft.attachments, ticket.promptId, undefined, ticket.ticket);
    },
  };
}
