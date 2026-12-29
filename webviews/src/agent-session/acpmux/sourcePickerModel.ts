import { isCloudChatFolder, isCloudMirrorFolder } from "./folderlessCloud";
import {
  githubFolder,
  githubFolderRepo,
  githubFullName,
  gitURLFolder,
  isGitURLFolder,
  type GitHubPickerState,
} from "./githubRepos";
import { githubRepository } from "./githubRepository";
import type { StringKey } from "./i18n";
import { activityTime, isAgentHome, projectLabel } from "./sessionList";

type GitHubAction = "connect" | "refresh" | "retry";
const HTTPS_PREFIX_RE = /^https:\/\//i;
const WS_RE = /\s/;
const AUTH_URL_RE = /^https?:\/\/[^/]*@/i;
const TRAILING_SLASH_RE = /\/+$/;
const FAST_HTTPS_GIT_URL_RE =
  /^https:\/\/(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*(?:\/([A-Za-z0-9\-._~!$&'()*+,;=:@/]*))?$/i;

export function githubSource(state: GitHubPickerState): {
  status: StringKey;
  action?: GitHubAction;
  message?: StringKey;
} {
  if (state.connecting || state.status?.connecting)
    return { status: "source.github.opening", message: "source.github.opening" };
  // The app's own GitHub panel is open, or the app is finishing what GitHub handed back: say so, no click needed.
  if (state.status?.progress === "on_github" && state.status.state !== "ready")
    return { status: "source.github.onGitHub", message: "source.github.onGitHubDetail" };
  if (state.status?.progress === "finishing" && state.status.state !== "ready")
    return { status: "source.github.finishing", message: "source.github.finishing" };
  if (!state.status) return { status: "harnesses.checking", message: "harnesses.checking" };
  if (state.status.state === "unavailable") {
    switch (state.status.reason) {
      case "signed_out":
        return { status: "source.github.signIn", action: "connect", message: "source.github.signInDetail" };
      case "not_configured":
        return { status: "composer.githubConnect", action: "connect" };
      case "not_allowed":
        return { status: "source.github.offForTeam", message: "source.github.notAllowed" };
      default:
        return { status: "source.github.offline", action: "refresh", message: "source.github.offlineDetail" };
    }
  }
  if (state.status.state === "not_connected")
    return {
      status: state.status.pendingApproval ? "source.github.needsApproval" : "composer.githubConnect",
      action: "connect",
      // What happens next, not only what is missing: the repositories come here once an owner approves (Leo 2026-11-25).
      ...(state.status.pendingApproval ? { message: "source.github.approvalNext" as const } : {}),
    };
  if (state.error)
    return { status: state.rateLimited ? "source.github.busy" : "source.github.offline", action: "retry" };
  if (state.query === null && state.repos?.length === 0 && !state.loading)
    return { status: "source.github.noRepos", message: "composer.githubNoRepos" };
  if (state.loading || !state.repos) return { status: "harnesses.checking", message: "source.github.loading" };
  return { status: "composer.envConnected" };
}

/// Add project's GitHub row, on its right: the words of its status (`githubSource`'s, which the row reads itself:
/// the row opens the GitHub page, and that page carries the status's action, Retry or Refresh), and the connected
/// account's name once the repositories are read (Cloud v2 answers the account of this Mac's gh login,
/// cloudV2GitHub.ts).
export function githubRowStatus(state: GitHubPickerState, status: StringKey, t: (key: StringKey) => string): string {
  const account = status === "composer.envConnected" ? state.status?.account : undefined;
  return account ? `${t(status)} · ${account}` : t(status);
}

function isQuerySpace(str: string, index: number): boolean {
  const code = str.charCodeAt(index);
  if (code <= 127) return code === 32 || (code >= 9 && code <= 13);
  return WS_RE.test(str[index]!);
}

export function matchesSourceQuery(text: string, query: string): boolean {
  const lower = text.toLowerCase();
  const q = query.toLowerCase();
  const len = q.length;
  let i = 0;
  while (i < len) {
    while (i < len && isQuerySpace(q, i)) i += 1;
    if (i >= len) break;
    const start = i;
    while (i < len && !isQuerySpace(q, i)) i += 1;
    const word = start === 0 && i === len ? q : q.slice(start, i);
    if (!lower.includes(word)) return false;
  }
  return true;
}

/// `disabled`: its machine cannot take a new chat now (offline, or already resuming) and has no action to start a
/// wait; a paused machine is not disabled, it resumes through its own action.
export type CloudFolder = {
  id: string;
  label: string;
  peer: string;
  machine: string;
  stage?: string;
  disabled?: boolean;
  /// The machine's own home, offered for a machine with no folder a chat worked in: a row of Add project's
  /// "Folder on a Cloud machine" only, never of the folder menu itself.
  home?: true;
  /// What tells this machine from another beside its name: the chat it ran last.
  note?: string;
  /// When a chat last worked in it (its newest chat's activity), for the folder menu's recent list.
  at?: number;
};

/// The Cloud folders the folder menu itself lists, under their machines' names: the folders chats worked in. A
/// machine's bare home (`home`) is offered under Add project only: listed here, every machine with no such folder
/// was a section of one row reading "~ /home/cmux".
export function menuCloudFolders(folders: readonly CloudFolder[]): CloudFolder[] {
  return folders.filter((folder) => !folder.home);
}

/// A chat whose start failed before any turn completed: its folder is no place a chat worked (cmux#76192).
/// `turnCount` counts dispatched turns, so a start whose first prompt went out and failed has 1; more means an
/// earlier turn ran there.
function neverStarted(session: { lane?: string; turnCount?: number; worked?: boolean }): boolean {
  return (session.lane === "failed" || session.lane === "lost") && !session.worked && (session.turnCount ?? 0) <= 1;
}

/// The folders chats worked in on Cloud machines, grouped by machine. Never a chat's private folder
/// (`~/chats/<chat>`), a folder of this Mac held for one chat (`~/chats/folders/<session>/<name>`), nor the folder
/// of a chat that never started: a failed start leaves no project and no machine section behind (cmux#76192).
export function cloudSourceFolders(
  sessions: readonly {
    peer?: string;
    where?: "cloud" | "device";
    cwd?: string;
    host?: string;
    lane?: string;
    turnCount?: number;
    worked?: boolean;
    activityAt?: number;
    updatedAt?: number;
  }[],
  machines: readonly { id: string; label: string; kind: string; detail?: string; disabled?: boolean }[],
  peerKinds: Readonly<Record<string, string>>,
): CloudFolder[] {
  const byPeer = new Map<string, (typeof machines)[number]>();
  for (let i = 0; i < machines.length; i += 1) {
    const machine = machines[i]!;
    byPeer.set(machine.id, machine);
  }
  const groups = new Map<string, Map<string, CloudFolder>>();
  for (let i = 0; i < sessions.length; i += 1) {
    const session = sessions[i]!;
    const peer = session.peer;
    if (
      !peer ||
      session.where === "device" ||
      !Object.prototype.hasOwnProperty.call(peerKinds, peer) ||
      peerKinds[peer] !== "cloud"
    )
      continue;
    const path = session.cwd?.replace(TRAILING_SLASH_RE, "");
    if (!path?.startsWith("/") || isCloudChatFolder(path) || isCloudMirrorFolder(path) || isAgentHome(path)) continue;
    if (neverStarted(session)) continue;
    const machine = byPeer.get(peer);
    let group = groups.get(peer);
    if (!group) {
      group = new Map<string, CloudFolder>();
      groups.set(peer, group);
    }
    const used = activityTime(session);
    const known = group.get(path);
    if (known) {
      if (used !== undefined && (known.at === undefined || used > known.at)) known.at = used;
      continue;
    }
    group.set(path, {
      id: path,
      label: projectLabel(path),
      peer,
      machine: machine?.label === peer ? (session.host ?? peer) : (machine?.label ?? session.host ?? peer),
      stage: machine?.detail,
      ...(machine?.disabled ? { disabled: true } : {}),
      ...(used !== undefined ? { at: used } : {}),
    });
  }
  const out: CloudFolder[] = [];
  for (const group of groups.values()) {
    for (const folder of group.values()) out.push(folder);
  }
  return out;
}

/** The selected repository is portable across machines. A Mac path is not. */
export function cloudRepositoryPick(folder: string | undefined, remote?: string): string | undefined {
  if (isGitURLFolder(folder)) return folder;
  const repo = githubFolderRepo(folder) ?? githubRepository(remote);
  return repo ? githubFolder(repo) : undefined;
}

/// Cloud v2 only: the folder of this Mac the folder chip names without a pick here (the tab's own project, the
/// host's start folder) goes to Cloud as itself, as it would start on This Mac. The bridge serves a folder to the
/// machine as it is read, so a large one costs nothing up front; the current Cloud copies a folder whole, so there
/// an unpicked one still goes as none (it once went as a 23 GB copy, cmux#53186). Never a repository or Git URL
/// (those are cloned), nor a path that is not this Mac's.
export function cloudV2ChipFolder(on: boolean, folder: string | undefined): string | undefined {
  return on && folder !== undefined && folder.startsWith("/") && !isGitURLFolder(folder) && !githubFolderRepo(folder)
    ? folder
    : undefined;
}

/// Why a typed Git URL names no repository to clone, or nothing when it is an https URL with an owner and a name.
function hasTwoPathSegments(path: string): boolean {
  let segments = 0;
  let pos = 0;
  while (pos < path.length) {
    while (pos < path.length && path.charCodeAt(pos) === 47) pos += 1;
    if (pos >= path.length) break;
    segments += 1;
    if (segments >= 2) return true;
    const next = path.indexOf("/", pos);
    if (next < 0) break;
    pos = next + 1;
  }
  return false;
}

export function gitURLValidation(url: string): StringKey | undefined {
  if (!HTTPS_PREFIX_RE.test(url) || WS_RE.test(url)) return "source.url.invalid";
  if (!url.includes("/.")) {
    const fast = FAST_HTTPS_GIT_URL_RE.exec(url);
    if (fast) return hasTwoPathSegments(fast[1] ?? "") ? undefined : "source.url.invalid";
  }
  try {
    const parsed = new URL(url);
    if (parsed.username || parsed.password || parsed.search || parsed.hash) return "source.url.credentials";
    return hasTwoPathSegments(parsed.pathname) ? undefined : "source.url.invalid";
  } catch {
    return "source.url.invalid";
  }
}

/// A Git URL typed into Add project with Cloud picked: nothing is cloned on this Mac. A GitHub repository (an https,
/// scp or ssh URL, or `owner/name`) becomes the chat's `github:owner/name` folder; any other host's https URL (GitLab
/// too) becomes `git:URL` (gitURLFolder). The Cloud machine clones either (AgentPaneCloudStart+Repository.swift, Rust's
/// `cloud_machine_repo_parse`).
export function cloudGitURLFolder(url: string): { folder: string } | { error: StringKey } {
  const typed = url.trim();
  const name = githubFullName(typed);
  if (name && !AUTH_URL_RE.test(typed)) return { folder: githubFolder(name) };
  const invalid = gitURLValidation(typed);
  if (invalid) return { error: invalid };
  return { folder: gitURLFolder(typed) };
}
