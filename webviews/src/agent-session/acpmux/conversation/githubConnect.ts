// "A connect is one inline card, one tap" (cmuxterm-hq docs/design/remote-integrations.md; Leo,
// 2026-11-10: "make that sequence of steps far more ergonomic, if not like nigh automatic. Just as
// few hurdles to jump through as possible"). A Cloud chat's GitHub call that failed because the
// team has no GitHub connection (or one that needs linking again, or leaves the repository out)
// becomes one card under the turn (GitHubConnectCard.tsx), with one Connect GitHub button. The
// reader keys on the two shapes the agent's side gives:
//   - the GitHub MCP tool error (acpmux github_mcp.rs `refusal_result`): `structuredContent.error`
//     with `connect.action === "accounts.githubConnect"`;
//   - the stderr line git and gh print on a Cloud VM (cmux-host github_cli.rs `Refused` Display:
//     `cmux github credential: OWNER/REPO: integration.not_found: … Next: … Connect GitHub …
//     \`cmux accounts github-connect\` …`), which the MCP error's text block repeats.
// One card per turn, not per call. Only the GitHub MCP server's own error and arguments name the
// repository; printed text never does (githubConnectCall).
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { mcpCall } from "./mcpCalls";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// The app action the card runs (Mac `accounts.githubConnect`: palette, Settings > Accounts >
/// GitHub, `cmux accounts github-connect`). The host runs it only on the person's gesture.
export const GITHUB_CONNECT_ACTION = "accounts.githubConnect";

/// The CLI command every refusal names (cmux-host github_cli.rs `CONNECT_GITHUB`): the line's
/// anchor, so the card's matcher reads the same words the agent's side writes.
export const GITHUB_CONNECT_CLI = "cmux accounts github-connect";

/// Why the chat needs a connect: none for this team, one that needs linking again, one that
/// does not cover the repository (GitHub's page picks it), or an owner the team's grant leaves out
/// entirely because the cmux GitHub App is not installed there (`policy.denied` with reason
/// `owner_not_connected`: its button installs the App).
/// `asked`: the agent asked for the connection itself (acpmux `settings_ask`, settingsAsk below).
/// `permissions-pending`: the cmux GitHub App asked for more (contents: read & write) and this installation has not
/// accepted yet (the API's `github.permissions_pending`): Sign in with GitHub opens the installation's page to accept.
export type GitHubConnectReason =
  | "not-connected"
  | "needs-reauth"
  | "not-covered"
  | "not-installed"
  | "permissions-pending"
  | "asked";

export type GitHubConnectNeed = {
  reason: GitHubConnectReason;
  /// `OWNER/REPO` the failed call named, when it named a well-formed one.
  repo?: string;
  /// The GitHub account or org the agent asked to connect (`settings_ask` `connection:github:ORG`).
  org?: string;
  /// The agent's one line on why it asked (`settings_ask` `why`), drawn as the card's line.
  why?: string;
  /// The failed call's id: the card's identity within its turn.
  callId: string;
};

/// A GitHub account or org name as GitHub allows it (1 to 39 letters, digits and inner dashes);
/// the Mac checks the same (AgentPaneRequest+Decoding.swift `isGitHubOwner`).
const GITHUB_OWNER_RE = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/;
const GIT_GH_COMMAND_RE = /(?:^|[\s;&|(])(?:git|gh)\s/;
const CMUX_REFUSAL_PREFIX_RE = /^cmux (?:github\b|could not get a token\b)/;
const BRACKET_CODE_SUFFIX_RE = /\[[a-z_.]+(?: [a-z_]+)?\]$/;
const GITHUB_CONNECT_CLI_TICK = `\`${GITHUB_CONNECT_CLI}\``;

export function isGitHubOwner(value: unknown): value is string {
  return typeof value === "string" && GITHUB_OWNER_RE.test(value);
}

/// acpmux's `settings_ask` tool (acpmux_mcp_settings_ask.rs; Leo, 2026-11-25: "what about just a
/// simple styled consistently popover for that specific setting? a la something similar to needs
/// you or whatever"): its name on acpmux's own server, and behind the folding `cmux` server.
export const SETTINGS_ASK = "settings_ask";
const SETTINGS_ASK_FOLDED = "acpmux_settings_ask";
const MAX_WHY = 160;

/// What a completed `settings_ask` call asks for: a GitHub connection, for an org or a repository
/// when it named a well-formed one. The tool already checked the target (a refused call is
/// failed); its arguments are read again here, and only well-formed names pass on.
export function settingsAskCall(tool: Tool): Omit<GitHubConnectNeed, "callId"> | undefined {
  if (tool.status !== "completed" || tool.command || tool.kind === "execute") return undefined;
  const call = mcpCall(tool);
  const named =
    call &&
    ((call.server === "acpmux" && call.tool === SETTINGS_ASK) ||
      (call.server === "cmux" && call.tool === SETTINGS_ASK_FOLDED));
  if (!named || !isRecord(call.args)) return undefined;
  const args = call.args;
  const text = (...keys: string[]): string | undefined => {
    for (let i = 0; i < keys.length; i += 1) {
      const value = args[keys[i]!];
      if (typeof value === "string") {
        const trimmed = value.trim();
        if (trimmed) return trimmed;
      }
    }
    return undefined;
  };
  const target = text("target", "setting", "connection", "id", "key", "name");
  if (!target) return undefined;
  const rest = target.startsWith("connection:") ? target.slice(11) : target;
  const colon = rest.indexOf(":");
  const provider = colon < 0 ? rest : rest.slice(0, colon);
  if (provider.toLowerCase() !== "github") return undefined;
  const rawScope = colon < 0 ? "" : rest.slice(colon + 1).trim();
  const scope = rawScope.replace(GITHUB_URL_PREFIX_RE, "").replace(TRAILING_SLASH_RE, "");
  const why = text("why", "reason", "message", "text")?.slice(0, MAX_WHY);
  const slash = scope.indexOf("/");
  const out: Omit<GitHubConnectNeed, "callId"> = { reason: "asked" };
  if (isGitHubRepo(scope)) {
    out.repo = scope;
    out.org = slash < 0 ? scope : scope.slice(0, slash);
  } else if (isGitHubOwner(scope)) {
    out.org = scope;
  }
  if (why) out.why = why;
  return out;
}

/// A GitHub repository's full name as GitHub allows it (an owner of up to 39 letters, digits and
/// inner dashes; a name of letters, digits, `.`, `_`, `-`, never `.` or `..`). The Mac checks the
/// same before it passes one on (AgentPaneRequest+Decoding.swift `isGitHubRepo`).
const GITHUB_URL_PREFIX_RE = /^https:\/\/github\.com\//;
const TRAILING_SLASH_RE = /\/$/;
const GITHUB_REPO_RE = /^([A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?)\/([A-Za-z0-9._-]{1,100})$/;

export function isGitHubRepo(value: unknown): value is string {
  if (typeof value !== "string" || value.length > 140) return false;
  const match = GITHUB_REPO_RE.exec(value);
  return Boolean(match && match[2] !== "." && match[2] !== "..");
}

const CODE =
  /\b(integration\.not_found|github\.not_connected|needs_reauth|policy\.denied|github\.permissions_pending)\b/;

/// The deny reason the agent side names after the code (`[policy.denied owner_not_connected]`,
/// `(policy.denied owner_not_connected)`) or in the MCP error's `reason`.
const NOT_INSTALLED = "owner_not_connected";
const POLICY_DENIED_NOT_INSTALLED = new RegExp(`\\bpolicy\\.denied ${NOT_INSTALLED}\\b`);

function reasonOf(code: string | undefined, denyReason?: string): GitHubConnectReason | undefined {
  if (code === "policy.denied" && denyReason === NOT_INSTALLED) return "not-installed";
  switch (code) {
    case "integration.not_found":
    case "github.not_connected":
      return "not-connected";
    case "needs_reauth":
      return "needs-reauth";
    case "policy.denied":
      return "not-covered";
    case "github.permissions_pending":
    case "permissions_pending":
      return "permissions-pending";
    default:
      return undefined;
  }
}

/// The cmux GitHub MCP server's name (acpmux `github_mcp.rs`; Claude titles its tools
/// `mcp__github__<tool>`, Codex passes `server: "github"`).
export const GITHUB_MCP_SERVER = "github";

/// What a tool call's failure asks of GitHub, or undefined for any other call. The repository comes
/// only from trusted structure: the cmux GitHub MCP server's own error and the call's arguments to
/// that server. Text a call printed never names it (a file the agent read, a page it fetched, or a
/// shell's output could print a refusal-shaped line naming any repository), so a git or gh refusal
/// draws the card with no repository and Connect asks GitHub without one.
export function githubConnectCall(tool: Tool): Omit<GitHubConnectNeed, "callId"> | undefined {
  const output = tool.output;
  // Only a call that failed: a completed call's output is content (a file, a page, an issue).
  if (tool.status !== "failed" || !output || !output.includes("github")) return undefined;
  // Large outputs: the refusal is a short line at the end of what the call printed.
  const text = output.length > 65_536 ? output.slice(-65_536) : output;
  // A shell call is never an MCP call, whatever its title says (Claude titles a Bash call with its
  // command's first line, so `mcp__github__x; cat f` would read as the server).
  const shellCall = Boolean(tool.command) || tool.kind === "execute";
  const mcp = shellCall ? undefined : mcpCall(tool);
  if (mcp) {
    if (mcp.server !== GITHUB_MCP_SERVER) return undefined;
    const argsRepo = repoOfArgs(mcp.args);
    const structured = structuredNeed(parseJSON(text));
    // The call's own arguments name the repository; the error's `repo` only when they name none.
    if (structured) return withValidRepo(structured.reason, argsRepo ?? structured.repo);
    const reason = lineReason(text);
    return reason ? withValidRepo(reason, argsRepo) : undefined;
  }
  // A shell call that ran git or gh: the agent side's refusal line, no repository.
  if (!tool.command || !GIT_GH_COMMAND_RE.test(tool.command)) return undefined;
  const reason = lineReason(text);
  return reason ? { reason } : undefined;
}

function lineReason(text: string): GitHubConnectReason | undefined {
  const line = refusalLine(text);
  if (!line) return undefined;
  const code = CODE.exec(line)?.[1];
  return reasonOf(code, POLICY_DENIED_NOT_INSTALLED.test(line) ? NOT_INSTALLED : undefined);
}

/// The turn's need: its last failed GitHub call that asks for a connect, over the turn's rows.
export function githubConnectNeed(rows: readonly AcpmuxRow[]): GitHubConnectNeed | undefined {
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const items = rows[at]!.kind === "activity" ? rows[at]!.items : undefined;
    if (!items) continue;
    for (let index = items.length - 1; index >= 0; index -= 1) {
      const tool = items[index]!.tool;
      if (!tool || tool.status === "pending" || tool.status === "in_progress") continue;
      const need = githubConnectCall(tool) ?? settingsAskCall(tool);
      if (need) return { ...need, callId: tool.id };
    }
  }
  return undefined;
}

function withValidRepo(reason: GitHubConnectReason, repo: string | undefined): Omit<GitHubConnectNeed, "callId"> {
  return isGitHubRepo(repo) ? { reason, repo } : { reason };
}

/// The refusal's one line: it starts with the agent side's own prefix (`cmux github credential:`,
/// `cmux github gh:`, or the MCP text's `cmux could not get a token`), names the CLI command, and
/// either names the next step (`Next: `, the MCP text) or ends with the code in brackets (git's
/// and gh's stderr: `… [policy.denied owner_not_connected]`). A file that merely mentions the
/// words (a source file read, a grep) is not one.
function refusalLine(text: string): string | undefined {
  if (!text.includes(GITHUB_CONNECT_CLI_TICK)) return undefined;
  let start = 0;
  const len = text.length;
  while (start <= len) {
    const end = text.indexOf("\n", start);
    const raw = end < 0 ? text.slice(start) : text.slice(start, end);
    const line = raw.trim();
    if (
      CMUX_REFUSAL_PREFIX_RE.test(line) &&
      line.includes(GITHUB_CONNECT_CLI_TICK) &&
      CODE.test(line) &&
      (line.includes("Next: ") || BRACKET_CODE_SUFFIX_RE.test(line))
    ) {
      return line;
    }
    if (end < 0) break;
    start = end + 1;
  }
  return undefined;
}

function repoOfArgs(args: unknown): string | undefined {
  if (!isRecord(args)) return undefined;
  const { owner, repo } = args;
  return typeof owner === "string" && typeof repo === "string" ? `${owner}/${repo}` : undefined;
}

/// The MCP error at the top of the call's result only (`structuredContent.error`, or `error` when
/// the harness keeps only structuredContent): never one nested in content, where a fetched file or
/// page could carry one.
function structuredNeed(value: unknown): { reason: GitHubConnectReason; repo?: string } | undefined {
  if (!isRecord(value)) return undefined;
  const error = isRecord(value.structuredContent) ? value.structuredContent.error : value.error;
  if (!isRecord(error) || !isRecord(error.connect) || error.connect.action !== GITHUB_CONNECT_ACTION) return undefined;
  const deny = typeof error.reason === "string" ? error.reason : undefined;
  const reason =
    reasonOf(typeof error.detail === "string" ? error.detail : undefined, deny) ??
    reasonOf(typeof error.code === "string" ? error.code : undefined, deny);
  if (!reason) return undefined;
  return typeof error.repo === "string" ? { reason, repo: error.repo } : { reason };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function parseJSON(text: string): unknown {
  const trimmed = text.trim();
  if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return trimmed;
  try {
    return JSON.parse(trimmed);
  } catch {
    return trimmed;
  }
}

/// Where the card is. `waiting`: the person tapped Connect and GitHub's page is open; the chat goes
/// on by itself when the person comes back to it. `continuing`: the card sent the chat's Continue.
/// `refused`: the app did not run Connect, with its reason when it gave one.
export type GitHubConnectPhase =
  | { kind: "idle" }
  | { kind: "opening" }
  | { kind: "waiting"; left: boolean }
  | { kind: "continuing" }
  | { kind: "refused"; reason?: string };

/// Each card's phase, by chat and turn, so a card the virtual transcript draws again (scrolled
/// away and back) keeps it, and the Continue it sent is sent once.
const phases = new Map<string, GitHubConnectPhase>();
const PHASES_KEPT = 64;

export function cardPhase(key: string): GitHubConnectPhase {
  const hit = phases.get(key);
  if (hit) {
    phases.delete(key);
    phases.set(key, hit);
    return hit;
  }
  return { kind: "idle" };
}

export function setCardPhase(key: string, phase: GitHubConnectPhase): void {
  phases.delete(key);
  phases.set(key, phase);
  if (phases.size > PHASES_KEPT) phases.delete(phases.keys().next().value!);
}

/// The phase after the page's visibility changed while the card waits: leaving marks it, coming
/// back after leaving goes on. Anything else stays.
export function afterVisibility(phase: GitHubConnectPhase, visible: boolean): GitHubConnectPhase | "continue" {
  if (phase.kind !== "waiting") return phase;
  if (!visible) return phase.left ? phase : { kind: "waiting", left: true };
  return phase.left ? "continue" : phase;
}

/// The offer as the pane wires it (App.tsx): Connect runs the app action with the repository and
/// this chat's link (the host hands it to GitHub's return); Continue sends the chat's Continue
/// prompt (turnActions.ts `CONTINUE_PROMPT`). Connect rejects with the app's reason when it did not run.
export type GitHubConnectOffer = {
  connect(repo: string | undefined, org?: string): Promise<void>;
  continue(): Promise<void>;
};
