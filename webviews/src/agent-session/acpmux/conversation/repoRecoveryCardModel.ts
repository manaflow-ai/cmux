import type { AcpmuxActivity } from "../model";
import { mcpCall } from "./mcpCalls";

/// The Cloud repository MCP server (acpmux cloud_repo_mcp.rs `SERVER_NAME`): Claude titles its
/// calls `mcp__cmux-cloud-repos__add_repo`.
const CLOUD_REPOS_SERVER = "cmux-cloud-repos";

function isRepoTool(tool: NonNullable<AcpmuxActivity["tool"]>): boolean {
  const title = tool.title;
  if (title === "list_repos" || title === "add_repo" || title.endsWith(".list_repos") || title.endsWith(".add_repo"))
    return true;
  // A shell call is never an MCP call, whatever its title says.
  if (tool.command || tool.kind === "execute") return false;
  const call = mcpCall(tool);
  return call?.server === CLOUD_REPOS_SERVER && (call.tool === "list_repos" || call.tool === "add_repo");
}

type Choice = { fullName: string; private?: boolean; source?: string };
export type RepoRecovery = {
  code: string;
  org?: string;
  installUrl?: string;
  choices?: Choice[];
  retry?: { action: string; args: Record<string, unknown>; wait_action?: string };
};

function payload(text: string | undefined): Record<string, unknown> | undefined {
  if (!text) return undefined;
  const start = text.indexOf("{");
  const end = text.lastIndexOf("}");
  if (start < 0 || end <= start) return undefined;
  try {
    const parsed = JSON.parse(text.slice(start, end + 1));
    if (parsed && typeof parsed === "object") return parsed as Record<string, unknown>;
  } catch {
    // Tool output may have a prose prefix; try the next JSON object below.
  }
  return undefined;
}

const HTTPS_SCHEME_RE = /^https:/i;
const FAST_GITHUB_HTTPS_RE =
  /^https:\/\/github\.com(?::([1-9]\d{0,4}))?\/[A-Za-z0-9\-._~!$&()*+,;=:@/%]*(?:\?[A-Za-z0-9\-._~!$&()*+,;=:@/?%]*)?(?:#[A-Za-z0-9\-._~!$&()*+,;=:@/?%]*)?$/;

export function githubInstallUrl(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  if (!value.includes("/.") && !value.includes("%2e") && !value.includes("%2E")) {
    const fast = FAST_GITHUB_HTTPS_RE.exec(value);
    if (fast) {
      const portStr = fast[1];
      if (portStr === undefined) return value;
      const port = Number(portStr);
      if (port <= 65_535 && port !== 443) return value;
    }
  }
  let start = 0;
  while (start < value.length && value.charCodeAt(start) <= 32) start += 1;
  if (
    !HTTPS_SCHEME_RE.test(start > 0 ? value.slice(start) : value) &&
    !value.includes("\t") &&
    !value.includes("\n") &&
    !value.includes("\r")
  ) {
    return undefined;
  }
  try {
    const url = new URL(value);
    return url.protocol === "https:" && url.hostname === "github.com" ? url.toString() : undefined;
  } catch {
    return undefined;
  }
}

export function repoRecoveryFor(tool: NonNullable<AcpmuxActivity["tool"]>): RepoRecovery | undefined {
  if (!isRepoTool(tool)) return undefined;
  const data = payload(tool.output);
  const code = data?.code;
  if (code !== "repo.needs_github" && code !== "repo.no_access" && code !== "repo.ambiguous") return undefined;
  const retry = data?.retry;
  const rawArgs = retry && typeof retry === "object" ? (retry as { args?: unknown }).args : undefined;
  const args = rawArgs && typeof rawArgs === "object" ? (rawArgs as Record<string, unknown>) : undefined;
  const safeArgs =
    typeof args?.repo === "string"
      ? typeof args.ref === "string"
        ? { repo: args.repo, ref: args.ref }
        : { repo: args.repo }
      : undefined;
  return {
    code,
    org: typeof data?.org === "string" ? data.org : undefined,
    installUrl: githubInstallUrl(data?.install_url),
    choices: Array.isArray(data?.choices)
      ? data.choices.filter((choice): choice is Choice => Boolean(choice) && typeof choice.fullName === "string")
      : undefined,
    retry:
      (retry as { action?: unknown } | undefined)?.action === "cloud.repo.add" && safeArgs
        ? {
            action: "cloud.repo.add",
            args: safeArgs,
            wait_action:
              (retry as { wait_action?: unknown }).wait_action === "cloud.repo.wait_github"
                ? "cloud.repo.wait_github"
                : undefined,
          }
        : undefined,
  };
}

/** How long the card waits for GitHub to confirm the install. The host caps one wait at 60 s. */
export const GITHUB_WAIT_MS = 60_000;

/**
 * Where the card is. A read that asking again clears (the connect link, GitHub's install) is asked
 * again on its own while the card shows (autoRetry.ts), so `noLink` and `notConnected` offer no
 * button of their own; only an attach that failed or waits on GitHub access offers one.
 */
export type RepoRecoveryPhase =
  | { kind: "idle" }
  /** Asking the app for a GitHub connect link, because the tool's error carried none. */
  | { kind: "linking" }
  /** The app had no connect link either; the card asks again on its own. */
  | { kind: "noLink" }
  /** The install page is open; the host checks GitHub until `until` (epoch ms). A wait the card
   * started again on its own has no `until`: a countdown that restarts reads as stuck. */
  | { kind: "waiting"; until?: number }
  /** The wait ended and GitHub still isn't connected; the card waits again on its own. */
  | { kind: "notConnected" }
  | { kind: "retrying" }
  /** Attached. `connected`: the card verified a GitHub connection on the way. */
  | { kind: "done"; connected: boolean }
  | { kind: "failed" };

export type RepoRecoveryActionId = "connect" | "getLink" | "reopen" | "retry" | "requestAccess" | "choose";

/** The catalog keys this card uses. The component translates them, so this module stays free of i18n. */
export type RepoRecoveryKey =
  | "cloudRepository.connectNeeded"
  | "cloudRepository.connect"
  | "cloudRepository.linking"
  | "cloudRepository.stillLinking"
  | "cloudRepository.waitingGithub"
  | "cloudRepository.openGithubAgain"
  | "cloudRepository.pending"
  | "cloudRepository.attached"
  | "cloudRepository.attachedRepo"
  | "cloudRepository.connectedAttached"
  | "cloudRepository.attachFailedRepo"
  | "cloudRepository.tryAgain"
  | "cloudRepository.noAccess"
  | "cloudRepository.grantNotCovered"
  | "cloudRepository.installOn"
  | "cloudRepository.requestAccess"
  | "cloudRepository.which"
  | "cloudRepository.thisRepository"
  | "cloudRepository.repositories"
  | "cloudRepository.github";

/** A string to show: a catalog key whose values may themselves be catalog strings, or a literal (a repository name). */
export type RepoRecoveryText =
  | { key: RepoRecoveryKey; values?: Record<string, string | RepoRecoveryText> }
  | { literal: string };
export type RepoRecoveryAction = { id: RepoRecoveryActionId; label: RepoRecoveryText; repo?: string };
export type RepoRecoveryView = {
  tone: "plain" | "quiet" | "error" | "done";
  message: RepoRecoveryText;
  actions: RepoRecoveryAction[];
  /** `waiting` counts down to this (epoch ms) beside its message: the wait's reason and its ETA. */
  until?: number;
  /** Set on the choice list, a named group. */
  group?: boolean;
};

/** The repository the failed call named, when the tool's retry contract carries an owner/name. */
export function recoveryRepo(recovery: RepoRecovery, chosen?: string): string | undefined {
  if (chosen) return chosen;
  const repo = recovery.retry?.args.repo;
  return typeof repo === "string" && repo.includes("/") ? repo : undefined;
}

const text = (key: RepoRecoveryKey, values?: Record<string, string | RepoRecoveryText>): RepoRecoveryText =>
  values ? { key, values } : { key };

/** "m:ss" left until `until`, never below 0:00. */
export function waitLeft(until: number, now: number): string {
  const seconds = Math.max(0, Math.ceil((until - now) / 1000));
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

/**
 * Every phase of the card to what it says and the one-click steps it offers. A missing install link
 * and a connect that didn't take yet are asked again on their own, so they read as the wait they are
 * (`stillTrying`, past the house deadline, says so in one quiet line); a failed attach offers Try again.
 */
export function repoRecoveryView(
  recovery: RepoRecovery,
  phase: RepoRecoveryPhase,
  chosen?: string,
  stillTrying = false,
): RepoRecoveryView | undefined {
  const repo = recoveryRepo(recovery, chosen);
  const target: RepoRecoveryText = repo ? { literal: repo } : text("cloudRepository.thisRepository");
  const canVerify = Boolean(recovery.retry);
  switch (phase.kind) {
    case "linking":
    case "noLink":
      return {
        tone: "quiet",
        message: text(stillTrying ? "cloudRepository.stillLinking" : "cloudRepository.linking"),
        actions: [],
      };
    case "waiting": {
      const reopen: RepoRecoveryAction[] = recovery.installUrl
        ? [{ id: "reopen", label: text("cloudRepository.openGithubAgain") }]
        : [];
      return phase.until === undefined
        ? { tone: "quiet", message: text("cloudRepository.waitingGithub"), actions: reopen }
        : { tone: "quiet", message: text("cloudRepository.waitingGithub"), actions: reopen, until: phase.until };
    }
    case "notConnected":
      return {
        tone: "quiet",
        message: text("cloudRepository.waitingGithub"),
        actions: recovery.installUrl ? [{ id: "reopen", label: text("cloudRepository.openGithubAgain") }] : [],
      };
    case "retrying":
      return { tone: "quiet", message: text("cloudRepository.pending"), actions: [] };
    case "done":
      return {
        tone: "done",
        message: repo
          ? text(phase.connected ? "cloudRepository.connectedAttached" : "cloudRepository.attachedRepo", { repo })
          : text("cloudRepository.attached"),
        actions: [],
      };
    case "failed":
      return {
        tone: "error",
        message: text("cloudRepository.attachFailedRepo", { target }),
        // retry-prompt-ok: attaching runs cloud.repo.add again, a change to the cloud machine the person chooses.
        actions: canVerify ? [{ id: "retry", label: text("cloudRepository.tryAgain") }] : [],
      };
    case "idle":
      break;
  }
  if (recovery.code === "repo.needs_github")
    return {
      tone: "plain",
      message: text("cloudRepository.connectNeeded", { target }),
      actions: [{ id: recovery.installUrl ? "connect" : "getLink", label: text("cloudRepository.connect") }],
    };
  if (recovery.code === "repo.no_access") {
    const actions: RepoRecoveryAction[] = [];
    if (recovery.installUrl)
      actions.push({
        id: "connect",
        label: text("cloudRepository.installOn", {
          target: recovery.org ?? text("cloudRepository.github"),
        }),
      });
    actions.push({ id: "requestAccess", label: text("cloudRepository.requestAccess") });
    // Access granted on GitHub (installed there, or the owner said yes): the same Add repository again, here.
    // retry-prompt-ok: the person grants access on GitHub first; only they know when it is done.
    if (canVerify) actions.push({ id: "retry", label: text("cloudRepository.tryAgain") });
    return {
      tone: "plain",
      // One line: whose grant leaves what out (Leo's gap 1: the person, not only the agent).
      message: recovery.org
        ? text("cloudRepository.grantNotCovered", { org: recovery.org })
        : text("cloudRepository.noAccess", { target: text("cloudRepository.thisRepository") }),
      actions,
    };
  }
  if (recovery.code === "repo.ambiguous" && recovery.choices?.length)
    return {
      tone: "plain",
      group: true,
      message: text("cloudRepository.which"),
      actions: recovery.choices.map((item) => ({
        id: "choose" as const,
        label: { literal: item.fullName },
        repo: item.fullName,
      })),
    };
  return undefined;
}
