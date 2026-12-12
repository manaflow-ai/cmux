// l10n-allow-file: gallery fixtures (sample prompts and agent errors), not shipped UI.
// A failed turn's error card (TurnRows.tsx TurnFailure; Leo 2026-10-22: "we need to have prettier
// errors" and "we also wanna make sure we have good recoverable/informative disk errors tailscale
// erros for acpmux"): the cause in one human line, the way out first, the agent's own words under
// Details with Copy. Compare arms shows the three surfaces of the `turn-error-card` experiment.
import { agentPaneEntry } from "../../../gallery/format";
import { activity, assistant, CATALOG, chat, row, summary, tool, user } from "../../../gallery/fixtures/acpmux";
import { TURN_RETRY } from "../model";
import { turnErrorCard } from "./turnErrorCard.experiment";

const prompt = "Run the sidebar tests and fix what fails";
/// The machine's acpmux runs the agent's own login (`agent-login-v1`), as a current Cloud machine's
/// does: the card leads with Sign in to Claude, which the gallery showed only Switch model without.
const AGENT_LOGIN = ["agent-login-v1"];
/// The 429 acpmux recorded on Leo's coordinator, as its `turn_result` carried it (`errorText`).
const rateLimit =
  "API Error: Request rejected (429) \u00b7 This request would exceed your account's rate limit. Please try again later.";

const failed = (error: string, errorCode?: string, fields: Parameters<typeof chat>[1] = {}) =>
  chat(
    [
      user(prompt, 6),
      assistant("Running the sidebar tests first.", 5.8),
      summary(5.5, {
        status: "failed",
        durationMs: 662_000,
        error,
        ...(errorCode ? { errorCode } : {}),
      }),
    ],
    fields,
  );

/// One dead turn of the run: the calls it got through before the 429, then its failed summary. The
/// work matters — the time's line only draws over a turn with something to fold, so a prompt and a
/// summary alone would show no "Failed after" at all (caught in review of #44475).
const deadTurn = (workAt: number, endAt: number, durationMs: number) => [
  activity(
    [
      tool("git pull -q --ff-only", "execute", "completed", {
        description: "Pulled the base",
        output: "ok\n",
        exitCode: 0,
      }),
      tool("Read webviews/src/pages/settings/Sidebar.tsx", "read", "completed", { output: "…\n" }),
    ],
    workAt,
  ),
  summary(endAt, { status: "failed", durationMs, toolCount: 2, error: rateLimit }),
];

/// Claude Code's own /compact, as its `available_commands_update` lists it.
const compactCommand = {
  name: "compact",
  description: "Clear conversation history but keep a summary in context",
};
const contextFull =
  'API Error: 400 {"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 212043 tokens > 200000 maximum"}}';

const cloudFailed = (error: string, fields: Parameters<typeof chat>[1] = {}) => {
  const snapshot = chat(
    [
      user(prompt, 6, { id: "cloud-request" }),
      summary(5.5, { status: "failed", error, prompt, retryRowId: "cloud-request" }),
    ],
    fields,
  );
  if (snapshot.summary) {
    delete snapshot.summary.host;
    delete snapshot.summary.hostKind;
  }
  return snapshot;
};

/// The harnesses' logins as the catalog names them, so the chat has a login to run (Sign in again).
const LOGINS: Record<string, string> = { claude: "claude /login", codex: "codex login" };
const signedOutCatalog = CATALOG.map((entry) =>
  LOGINS[entry.id] ? { ...entry, auth: { login: LOGINS[entry.id]! } } : entry,
);
const notLoggedIn = "Not logged in · Please run /login";
const LOGIN_ENDED =
  "acpmux runs in a macOS login that ended (a log out or a WindowServer crash), so this agent cannot read your keychain or your preferences. Quit and reopen cmux, or run `acpmux daemon shutdown` in a terminal and send your message again: acpmux then starts in the login you are in now. Your chats are kept.";
const signedOut = (fields: Parameters<typeof chat>[1] = {}) =>
  failed(notLoggedIn, undefined, { catalog: signedOutCatalog, ...fields });

export default agentPaneEntry({
  id: "agent-pane.turn-error-card",
  title: "Turn error card",
  area: "Agent pane",
  height: 300,
  covers: ["agent-session/acpmux/conversation/TurnRows.tsx#TurnFooter", "agent-session/acpmux/failureCopy.ts"],
  keywords: [
    "error",
    "failure",
    "unreachable",
    "retry",
    "disk full",
    "tailscale",
    "agent process closed",
    "context window",
    "compact",
  ],
  variants: {
    "cloud-missing": {
      note: "Owner VM without a Claude login: explains the missing credential and offers the sign-in on the machine. Compare the three existing surfaces; keep the glass card.",
      ready: { cloudMachineID: "gallery-vm" },
      mockCapabilities: AGENT_LOGIN,
      snapshot: cloudFailed("Claude failed to authenticate: credential is missing"),
    },
    "cloud-expired": {
      note: "Expired login: the cause and the same sign-in, with no provider output in the sentence.",
      ready: { cloudMachineID: "gallery-vm" },
      mockCapabilities: AGENT_LOGIN,
      snapshot: cloudFailed("OAuth token expired (HTTP 401)"),
    },
    "cloud-rejected": {
      note: "Rejected login: preserves the HTTP status and offers the sign-in on this Cloud machine.",
      ready: { cloudMachineID: "gallery-vm" },
      mockCapabilities: AGENT_LOGIN,
      snapshot: cloudFailed("HTTP 403 Forbidden"),
    },
    "cloud-expired-no-agent-login": {
      note: "The same expired login on a machine whose acpmux runs no agent login (an older one) and whose chat names no login command: Switch model is the card's way on.",
      ready: { cloudMachineID: "gallery-vm" },
      snapshot: cloudFailed("OAuth token expired (HTTP 401)"),
    },
    "cloud-expired-older-machine": {
      note: "The same expired login on an older machine (no agent-login-v1) whose agent's login finishes from the Mac's browser (Claude Code's pasted code; Codex's plain codex login is not offered): Sign in again leads, running that login in a terminal on the machine, and one sentence says why.",
      ready: { cloudMachineID: "gallery-vm" },
      snapshot: cloudFailed("OAuth token expired (HTTP 401)", { catalog: signedOutCatalog }),
    },
    "usage-limit-resets": {
      note: 'Claude Code\'s used-up subscription limit names its reset (`|epoch`): the card says when it resets, not "in a moment".',
      snapshot: failed("Claude AI usage limit reached|1764003600"),
    },
    "usage-limit-included": {
      note: "The plan's included amount, used up, with its `resets_at`: the same sentence with that date.",
      snapshot: failed(
        'API Error: 402 Payment Required {"error":{"code":"usage.included_reached","message":"You used the AI amount included in your plan for this month.","type":"insufficient_quota","details":{"resets_at":"2026-12-01T00:00:00.000Z"}}}',
      ),
    },
    "usage-limit-no-time": {
      note: "A used-up limit that names its reset only as a span: the account card, with the span as its reset (cmux#55066).",
      snapshot: failed("usage limit reached, resets in 3h"),
    },
    "cloud-no-team-account": {
      note: "A team Cloud machine whose team has no Codex account: the card names the team's way (cr add), and Use an API key goes on now where the machine signs agents in.",
      ready: { cloudMachineID: "gallery-vm" },
      snapshot: cloudFailed("Codex needs a team account on this machine: run cr add codex to add one"),
    },
    "trust-pending": {
      note: "The folder's trust question is open: Trust folder answers it from the card, where the pane may answer for the folder.",
      snapshot: failed("trust.pending: answer the trust question for the folder first"),
    },
    "trust-untrusted": {
      note: "Not now stands for the folder: Trust folder from the card, as a failed send's card offers it.",
      snapshot: failed("trust.untrusted: the folder is not trusted"),
    },
    "agent-closed": {
      note: 'Leo\'s screenshot: "agent process closed" reads as the agent quitting, with Retry and the raw words under Details.',
      snapshot: failed("agent process closed"),
    },
    "disk-full": {
      note: "A full disk names the disk and what to do, not the write that failed.",
      snapshot: failed(
        "agent process closed\nstderr: Error: ENOSPC: no space left on device, write '/Users/me/.claude/projects/x.jsonl'",
      ),
    },
    "login-ended": {
      note: "acpmux runs in a macOS login that ended (a log out or a display crash): the line says to reopen cmux, with no Sign in and no Retry, which would fail the same way.",
      snapshot: failed(LOGIN_ENDED, "daemon.login_session_ended"),
    },
    "codex-config": {
      note: 'Lucas\'s fresh Codex chat: "failed to load workspace requirements" names the settings to check, with the raw words under Details.',
      snapshot: failed("failed to load workspace requirements: invalid input parameter", undefined, {
        harness: "codex",
        model: "gpt-6-astra",
      }),
    },
    tailscale: {
      note: "A chat on another machine that the tailnet no longer reaches.",
      snapshot: failed("peer build-box unreachable: dial tcp build-box.tail0e5a.ts.net:4717: i/o timeout"),
    },
    typed: {
      note: "acpmux's typed reason (`errorCode`) wins over the words: a disk error whose text says only that it could not write.",
      snapshot: failed("could not write the session journal", "disk.full"),
    },
    "spawn-failed": {
      note: "The agent's command is missing.",
      snapshot: failed("failed to spawn agent: spawn claude-code-acp ENOENT"),
    },
    "rate-limited": {
      note: "Capacity after the turn did work (Lawrence 2026-10-29): Continue leads and resumes the turn with its context (Return on the focused card), Switch model beside it.",
      snapshot: failed("API Error: 529 overloaded_error"),
    },
    "forked-from-claude": {
      note: "A Claude chat that hit capacity, forked onto Antigravity: historical error cards above the fork divider still name Claude Code, never Antigravity.",
      height: 460,
      snapshot: chat(
        [
          user("Reduce the gray background flash when switching loading workspaces", 12),
          assistant(
            "The right branch is `feat-cmux-next`. I'll recreate the worktree off `feat-cmux-next` instead.",
            11.5,
          ),
          summary(11, {
            status: "failed",
            durationMs: 1_481_000,
            error: "API Error: 529 overloaded_error",
          }),
          row("notice", 10, {
            id: "forked-from-42",
            text: "Forked from another chat. Everything above is from that chat.",
            forkFromHarness: "claude",
          }),
          row("notice", 9.9, {
            id: "fork-note-42",
            text: "This fork starts from the chat's transcript.",
          }),
          user("continue", 1),
        ],
        {
          harness: "antigravity",
          model: "gemini-4-neon",
          catalog: [...CATALOG, { id: "antigravity", name: "Antigravity", models: [] }],
        },
      ),
    },
    // Leo's coordinator looped on 429s for hours and every dead turn read "Worked for Ns", so the
    // chat looked busy while nothing ran (cmux#24312 gave the card; the time's own line still said
    // work). A run of dead turns has to read as dead at a glance, before anything is expanded.
    "failed-run": {
      note: "A chat whose turns all died on a 429: every time reads Failed after, never Worked for, so a dead chat never looks like it is quietly working.",
      height: 560,
      snapshot: chat([
        user("Land the sidebar fix", 24),
        ...deadTurn(23.6, 23.4, 38_000),
        user("Retry the land", 16),
        ...deadTurn(15.7, 15.5, 41_000),
        user("Try once more", 8),
        ...deadTurn(7.8, 7.6, 36_000),
      ]),
    },
    "rate-limited-before-work": {
      note: "Capacity before anything ran: Retry leads and sends the prompt again, Switch model beside it.",
      snapshot: chat([
        user(prompt, 6),
        summary(5.9, {
          status: "failed",
          durationMs: 4_000,
          error: "API Error: 529 overloaded_error",
        }),
      ]),
    },
    // c-763204aef8 (asks board: "API-error turn shows an empty 'Worked for Ns'"): the turn's only step
    // was an omitted thought, which draws nothing, and it folded under a line that opened to nothing.
    "rate-limited-after-omitted-thought": {
      note: "A Codex turn that thought (omitted, nothing to read) and then hit a 429: Failed after 6s stays over the card as words alone (no chevron, nothing to open), and Retry leads since nothing ran.",
      snapshot: chat(
        [
          user(prompt, 6),
          activity([{ kind: "thought", text: "" }], 5.95),
          summary(5.9, { status: "failed", durationMs: 6_000, error: rateLimit }),
        ],
        { harness: "codex", model: "gpt-6-astra" },
      ),
    },
    "details-placement-wide": {
      note: "Rate-limit card at a wide width: Details reserves its own action row before and after opening.",
      snapshot: failed(
        "API Error: Request rejected (429). This request would exceed your account's rate limit. Please try again later.",
      ),
    },
    "details-placement-narrow": {
      note: "Rate-limit card before work at a narrow width: Retry, Switch model and Details keep stable rows.",
      snapshot: chat([
        user(prompt, 6),
        summary(5.9, {
          status: "failed",
          durationMs: 4_000,
          error:
            "API Error: Request rejected (429). This request would exceed your account's rate limit. Please try again later.",
        }),
      ]),
    },
    "details-placement-long": {
      note: "Long rate-limit text: opening the raw error expands below the same Details disclosure slot.",
      snapshot: failed(
        "API Error: Request rejected (429). This request would exceed your account's rate limit. Please try again later.\nrequest-id: gallery-rate-limit\nretry-after: 60",
      ),
    },
    // Leo 2026-11-03, on a card that led with Switch model when the server could not be reached: "this
    // ui is pretty awkward looking". Retry leads a connection failure; Switch model only follows it.
    "server-unreachable": {
      note: "The model's server could not be reached before anything ran: Retry leads (filled) and runs acpmux's turn retry, Switch model follows it outlined.",
      snapshot: chat([
        user(prompt, 6),
        summary(5.9, {
          status: "failed",
          durationMs: 4_000,
          error: "API Error: Connection error.",
        }),
      ]),
    },
    "server-unreachable-retrying": {
      note: "The Retry went and its attempt cannot reach the model either: the live line says Can't reach the model · retrying (2 of 10) (cmux#34306), and the earlier card keeps Switch model outlined, never filled.",
      snapshot: chat(
        [
          user(prompt, 6),
          summary(5.9, {
            status: "failed",
            durationMs: 4_000,
            error: "API Error: Connection error.",
          }),
          row("typing", 0.5, {
            id: TURN_RETRY,
            retry: { attempt: 2, maxRetries: 10, errorStatus: 503, error: "server_error" },
          }),
        ],
        { isWorking: true },
      ),
    },
    "no-credit": {
      note: "The account behind the chat's own API key is out of credit (a 400 that says so): the card says to add credit to that account; Switch model leads, Retry after it for once credit is added.",
      snapshot: failed(
        'API Error: 400 {"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the API. Please go to Plans & Billing to upgrade or purchase credits."}}',
      ),
    },
    "no-credit-quota": {
      note: "The same out-of-credit answer as a 429 that names a quota (`insufficient_quota`): no-credit, not rate limited, since waiting does not help.",
      snapshot: failed(
        'unexpected status 429 Too Many Requests: {"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota"}}',
        undefined,
        { harness: "codex", model: "gpt-6-astra" },
      ),
    },
    "cloud-sign-in-aws": {
      note: "A chat on a cloud provider whose SSO sign-in expired, its profile unknown: the card says to run `aws sso login --profile` with the profile this agent uses, then Retry.",
      snapshot: failed(
        "Error loading SSO Token: The SSO session associated with this profile has expired or is otherwise invalid.",
      ),
    },
    "cloud-credentials": {
      note: "The same provider refused credentials that name no SSO (static keys, ExpiredTokenException): the card says to sign in again or update the keys, with no command it cannot be sure of.",
      snapshot: failed("API Error: 403 ExpiredTokenException: The security token included in the request is expired"),
    },
    "cloud-sign-in-google": {
      note: "The same when application default credentials need reauthentication: the card names `gcloud auth application-default login`.",
      snapshot: failed(
        "Reauthentication is needed. Please run `gcloud auth application-default login` to reauthenticate.",
      ),
    },
    "model-error": {
      note: "A failure about the model's route (its API key was refused): Switch model leads, filled, Retry after it.",
      snapshot: chat([
        user(prompt, 6),
        summary(5.9, { status: "failed", durationMs: 4_000, error: "invalid x-api-key" }),
      ]),
    },
    "context-full": {
      note: "A long chat that outgrew the model's context window: Compact (the agent's /compact) first, Retry after it. Before, it read as an unknown failure whose Retry failed the same way.",
      snapshot: failed(contextFull, undefined, { commands: [compactCommand] }),
    },
    "context-full-no-compact": {
      note: "The same failure from an agent that lists no /compact: Retry stays the way out.",
      snapshot: failed(contextFull),
    },
    "sign-in": {
      note: "Claude Code's login expired mid-chat: Sign in again leads (filled) and runs the login, Continue follows for once it is done, then Switch model.",
      snapshot: signedOut(),
    },
    "sign-in-cannot-send": {
      note: "The same expired login in a chat this pane cannot send to (a Codex chat seen over a remote connection): Sign in again leads, Switch model after it, and no Continue or Retry.",
      snapshot: signedOut({ harness: "codex", model: "gpt-6-astra", origin: "remote" }),
    },
    unknown: {
      note: "An error nothing names still reads human; its words are under Details.",
      snapshot: failed("RpcError(-32603): internal error: unexpected end of frame (state=Streaming, seq=4417)"),
    },
    details: {
      note: "Details open: the agent's own words and Copy error.",
      snapshot: failed("agent process closed"),
      play: async (ctx) => {
        await ctx.click({ selector: ".cv-turn-error__details summary" });
      },
    },
  },
  experiment: {
    definition: turnErrorCard,
    script: [
      {
        name: "open Details",
        run: async (ctx) => {
          await ctx.click({ selector: ".cv-turn-error__details summary" });
        },
      },
    ],
  },
});
