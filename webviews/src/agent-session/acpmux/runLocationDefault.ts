/// Where a new chat runs by default (Labs, cloudRun.ts): from its folder and that folder's history.
/// The folder's newest chat says it. A chat that ran on this Mac in the folder keeps the default on
/// this Mac; a chat that a Cloud start or Move to Cloud put on a Cloud machine from the folder makes
/// it Cloud. A folder with no chats yet runs here, as before. Leo, 2026-10-28: "you can just say ...
/// where should this chat run and stuff, and that's just about it".
///
/// The history is acpmux's own chat list, so it holds across launches with nothing new stored. A
/// chat that went to Cloud from a folder is found by the folder the copy made on the machine: the
/// app copies a folder's checkout (the folder or the nearest one above it holding `.git`) to
/// `<work root>/<name>-<hash>` there, plus the folder's path inside the checkout
/// (CmuxNextCloud CloudMoveFolder `remoteName` and `remote(under:)`, under CloudMoveSetup
/// `workRoots`). The page can't see which folder holds `.git`, so every folder from the chat's up to
/// the disk's root is a candidate; only one is the copy's name.
import { utf8Encoder } from "../../ui/utf8";
import { listed, type AcpmuxSessionEntry } from "./sessionList";

export type PeerRunLocation = `peer:${string}`;
export type RunLocation = "local" | "cloud" | PeerRunLocation;
/// Valid `agentPane.newChatsIn` placement settings: `"local"`, `"cloud"`, `"auto"`, or `"peer:<name>"`.
export type NewChatPlacement = "local" | "cloud" | "auto" | PeerRunLocation;

/// Portable execution preference declared in `.cmux/setup.json` (`placement.prefer`).
export type PlacementPreference = "local" | "remote" | "devbox" | "cloud";

/// Actionable placement hint parsed from `.cmux/setup.json` (mirrors `acpmux::placement::repo_manifest`).
export type RepoPlacementHint = {
  prefer?: PlacementPreference;
  localGitFetchRestricted?: boolean;
};

/// Turn-0 placement inputs available when deciding where a new chat should start.
export type Turn0PlacementContext = {
  /// Parsed `.cmux/setup.json` placement hint for the repo, if any.
  repoHint?: RepoPlacementHint;
  /// Known peer names in preference order.
  peers?: readonly string[];
  /// Per-peer connectivity map (`false` = offline; omitted = assumed connected).
  peerConnected?: Readonly<Record<string, boolean>>;
  /// Per-peer health map (`false` = overloaded/stale/unhealthy; omitted = healthy).
  peerHealthy?: Readonly<Record<string, boolean>>;
  /// Per-peer host kind (`"ssh"` devbox vs `"cloud"`).
  peerKinds?: Readonly<Record<string, "ssh" | "cloud">>;
  /// Daemon-configured default machine name (preferred when connected & healthy).
  defaultMachine?: string | null;
  /// Whether cmux Cloud is offered as a target (defaults to true).
  cloudAvailable?: boolean;
};

const PEER_PREFIX = "peer:";
const RESERVED_DEFAULT_MACHINES = new Set(["local", "auto", "auto-build"]);

export function peerRunLocation(peer: string): PeerRunLocation {
  return `${PEER_PREFIX}${peer}`;
}

export function isValidPeerName(name: string): boolean {
  if (!name) return false;
  for (let i = 0; i < name.length; i += 1) {
    const code = name.charCodeAt(i);
    if (code < 0x21 || code > 0x7e || code === 0x2f /* / */ || code === 0x5c /* \ */) return false;
  }
  return true;
}

export function parseNewChatPlacement(raw: unknown): NewChatPlacement | undefined {
  if (typeof raw !== "string") return undefined;
  if (raw === "local" || raw === "cloud" || raw === "auto") return raw;
  if (raw.startsWith(PEER_PREFIX)) {
    const name = raw.slice(PEER_PREFIX.length);
    return isValidPeerName(name) ? peerRunLocation(name) : undefined;
  }
  return undefined;
}

export function runLocationPeer(location: NewChatPlacement | undefined): string | undefined {
  return location?.startsWith(PEER_PREFIX) ? location.slice(PEER_PREFIX.length) || undefined : undefined;
}

function parsePlacementPreference(raw: unknown): PlacementPreference | undefined {
  if (typeof raw !== "string") return undefined;
  const normalized = raw.trim().toLowerCase();
  if (normalized === "local" || normalized === "remote" || normalized === "devbox" || normalized === "cloud") {
    return normalized;
  }
  return undefined;
}

/// Fail-open parser for `.cmux/setup.json` placement hints (`placement` or legacy `execution` block,
/// or a direct `{prefer, localGitFetchRestricted}` object). Unknown fields and malformed JSON return undefined.
export function parseRepoPlacementHint(raw: unknown): RepoPlacementHint | undefined {
  let root: unknown = raw;
  if (typeof raw === "string") {
    try {
      root = JSON.parse(raw);
    } catch {
      return undefined;
    }
  }
  if (!root || typeof root !== "object" || Array.isArray(root)) return undefined;
  const obj = root as Record<string, unknown>;
  let block: Record<string, unknown> | undefined;
  if ("placement" in obj) {
    const p = obj.placement;
    if (!p || typeof p !== "object" || Array.isArray(p)) return undefined;
    block = p as Record<string, unknown>;
  } else if ("execution" in obj) {
    const e = obj.execution;
    if (!e || typeof e !== "object" || Array.isArray(e)) return undefined;
    block = e as Record<string, unknown>;
  } else if ("prefer" in obj || "localGitFetchRestricted" in obj) {
    block = obj;
  } else {
    return undefined;
  }
  const prefer = parsePlacementPreference(block.prefer);
  const localGitFetchRestricted = block.localGitFetchRestricted === true;
  if (!prefer && !localGitFetchRestricted) return undefined;
  return { ...(prefer ? { prefer } : {}), ...(localGitFetchRestricted ? { localGitFetchRestricted: true } : {}) };
}

/// Whether a parsed repo placement hint prefers executing off the local machine.
export function repoHintPrefersRemote(hint: RepoPlacementHint | undefined): boolean {
  if (!hint) return false;
  if (hint.prefer === "local") return false;
  if (hint.prefer === "remote" || hint.prefer === "devbox" || hint.prefer === "cloud") return true;
  return hint.localGitFetchRestricted === true;
}

function isPeerEligible(peer: string, context: Turn0PlacementContext, kind?: "ssh" | "cloud"): boolean {
  if (!isValidPeerName(peer)) return false;
  if (context.peerConnected && Object.hasOwn(context.peerConnected, peer) && context.peerConnected[peer] === false) {
    return false;
  }
  if (context.peerHealthy && Object.hasOwn(context.peerHealthy, peer) && context.peerHealthy[peer] === false) {
    return false;
  }
  if (kind === "ssh") return context.peerKinds?.[peer] !== "cloud";
  if (kind === "cloud") return context.peerKinds?.[peer] === "cloud";
  return true;
}

/// Select the best connected, healthy peer from `context`, preferring `defaultMachine` when eligible.
export function selectHealthyPeer(
  context: Turn0PlacementContext | undefined,
  kind?: "ssh" | "cloud",
): string | undefined {
  const peers = context?.peers;
  if (!context || !peers || peers.length === 0) return undefined;
  const eligible = peers.filter((peer) => isPeerEligible(peer, context, kind));
  if (eligible.length === 0) return undefined;
  const dm = typeof context.defaultMachine === "string" ? context.defaultMachine.trim() : "";
  if (dm && !RESERVED_DEFAULT_MACHINES.has(dm.toLowerCase())) {
    const exact = eligible.find((peer) => peer === dm);
    if (exact) return exact;
    const lower = dm.toLowerCase();
    const ciMatches = eligible.filter((peer) => peer.toLowerCase() === lower);
    if (ciMatches.length === 1) return ciMatches[0];
  }
  return eligible[0];
}

/// Resolve a `.cmux/setup.json` repo placement hint into a concrete `RunLocation` given peer & Cloud health.
export function resolveRepoHintLocation(context: Turn0PlacementContext | undefined): RunLocation | undefined {
  const hint = context?.repoHint;
  if (!hint) return undefined;
  const cloudOk = context?.cloudAvailable !== false;
  if (hint.prefer === "local") return "local";
  if (hint.prefer === "cloud") {
    if (cloudOk) return "cloud";
    if (hint.localGitFetchRestricted) {
      const peer = selectHealthyPeer(context, "ssh");
      return peer ? peerRunLocation(peer) : undefined;
    }
    return undefined;
  }
  if (hint.prefer === "devbox" || hint.prefer === "remote" || (!hint.prefer && hint.localGitFetchRestricted)) {
    const devbox = selectHealthyPeer(context, "ssh");
    if (devbox) return peerRunLocation(devbox);
    if (cloudOk) return "cloud";
    return undefined;
  }
  return undefined;
}

/// Where a new chat runs when its composer picks nothing:
/// 1. Explicit target in Settings (`agentPane.newChatsIn`: `"cloud"` or `"peer:<name>"`) always wins.
/// 2. Explicit prior user pick (`picked`, lastNewChatPlace.ts) wins next.
/// 3. Folder history (`folderDefault`, folderRunLocation) wins next.
/// 4. Repo placement hint (`.cmux/setup.json` via `context.repoHint`) selects a healthy peer / Cloud target
///    for brand-new folders instead of defaulting blindly to local.
/// 5. In `"auto"` mode without a repo hint, prefers a healthy connected devbox peer when available.
/// 6. Otherwise undefined (this Mac, as before). The composer's own pick always wins over this (App.tsx).
export function newChatRunLocation(
  newChatsIn: NewChatPlacement,
  folderDefault: RunLocation | undefined,
  picked?: RunLocation,
  context?: Turn0PlacementContext,
): RunLocation | undefined {
  if (newChatsIn === "cloud") return "cloud";
  const settingPeer = runLocationPeer(newChatsIn);
  if (settingPeer) return peerRunLocation(settingPeer);
  if (picked !== undefined) return picked;
  if (folderDefault !== undefined) return folderDefault;
  const hintLocation = resolveRepoHintLocation(context);
  if (hintLocation !== undefined) return hintLocation;
  if (newChatsIn === "auto") {
    const devbox = selectHealthyPeer(context, "ssh");
    if (devbox) return peerRunLocation(devbox);
  }
  return undefined;
}

/// The folder whose history sets a new chat's default place: the first folder the chat showed, kept
/// for that chat (`chat`: its session or New Tab adoption). A folder picked after it never moves the
/// chat between This Mac and Cloud (cmux#47677: the folder, the place and the model are each their
/// own pick); a new chat reads its own first folder again.
export function defaultFolderFor(
  kept: { chat: string; folder: string } | undefined,
  chat: string,
  folder: string | undefined,
): { chat: string; folder: string } | undefined {
  if (kept?.chat === chat) return kept;
  return folder ? { chat, folder } : undefined;
}

/// The machine's folders for copied folders (CloudMoveSetup `workRoots`), in the app's order.
export const CLOUD_WORK_ROOTS = ["/home/cmux/work", "/root/work"] as const;

/// `path` with `.` and `..` resolved and no trailing slash (CloudMoveFolder `normalized`); undefined
/// for a relative path or one that climbs above the disk's root.
export function normalizedFolder(path: string | undefined): string | undefined {
  if (!path?.startsWith("/")) return undefined;
  const parts: string[] = [];
  for (const part of path.split("/")) {
    if (part === "" || part === ".") continue;
    if (part === "..") {
      if (parts.pop() === undefined) return undefined;
      continue;
    }
    parts.push(part);
  }
  return "/" + parts.join("/");
}

/// The copied folder's name on a machine (CloudMoveFolder `remoteName`): the folder's own name and
/// the low 24 bits of the 32-bit FNV-1a hash of its path's UTF-8 bytes, as 6 hex digits.

export function cloudFolderName(root: string): string {
  let hash = 0x811c9dc5;
  let ascii = true;
  for (let i = 0; i < root.length; i += 1) {
    const code = root.charCodeAt(i);
    if (code >= 0x80) {
      ascii = false;
      break;
    }
    hash ^= code;
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  if (!ascii) {
    hash = 0x811c9dc5;
    for (const byte of utf8Encoder.encode(root)) {
      hash ^= byte;
      hash = Math.imul(hash, 0x01000193) >>> 0;
    }
  }
  const slash = root.lastIndexOf("/");
  const name = (slash < 0 ? root : root.slice(slash + 1)) || "folder";
  return `${name}-${(hash & 0xffffff).toString(16).padStart(6, "0")}`;
}

/// Every folder a chat in `folder` could have on a Cloud machine: for each folder from `folder` up
/// (each could be the checkout the app copied), under each work root.
export function cloudFolders(folder: string): Set<string> {
  const paths = new Set<string>();
  const start = normalizedFolder(folder);
  if (!start || start === "/") return paths;
  for (let root = start; root !== "/" && root !== ""; root = root.slice(0, root.lastIndexOf("/")) || "/") {
    const inside = start.slice(root.length);
    for (const work of CLOUD_WORK_ROOTS) paths.add(`${work}/${cloudFolderName(root)}${inside}`);
  }
  return paths;
}

/// A Cloud start's copy goes one level deeper: `<work root>/chats/<send key>/<attempt>/<name>-<hash>`
/// (AgentPaneCloudStart `remotePlace`, CloudStartChat `place`). This is that path with the start's
/// own place taken out, so it reads as a Move to Cloud copy; any other path comes back as it was.
export function withoutStartPlace(cwd: string): string {
  for (const work of CLOUD_WORK_ROOTS) {
    const prefix = `${work}/chats/`;
    if (!cwd.startsWith(prefix)) continue;
    const rest = cwd.slice(prefix.length).split("/");
    // The send key and the attempt, then at least the copied folder's name.
    if (rest.length < 3 || !rest[0] || !rest[1] || !rest[2]) return cwd;
    return `${work}/${rest.slice(2).join("/")}`;
  }
  return cwd;
}

type Peers = Readonly<Record<string, "ssh" | "cloud">> | undefined;

/// Where a chat of the list runs: this Mac, a Cloud machine, or an SSH/acpmux peer (`peer:<name>`).
function placeOf(session: AcpmuxSessionEntry, peerKinds: Peers): RunLocation | undefined {
  if (session.hostKind === "cloud") return "cloud";
  if (!session.peer) return "local";
  return peerKinds?.[session.peer] === "cloud" ? "cloud" : peerRunLocation(session.peer);
}

/// When a chat began, for "newest": its creation, else its last activity, else its last write.
const startedAt = (session: AcpmuxSessionEntry) => session.createdAt ?? session.activityAt ?? session.updatedAt ?? 0;

/// Where `folder`'s newest chat ran (undefined: the folder has none, or no folder). Only chats the
/// lists show count (`listed`): a side chat follows its chat, and an archived chat is put away.
export function folderRunLocation(
  folder: string | undefined,
  sessions: readonly AcpmuxSessionEntry[],
  peerKinds?: Peers,
): RunLocation | undefined {
  const local = normalizedFolder(folder);
  if (!local || local === "/") return undefined;
  const remote = cloudFolders(local);
  let newest: { at: number; where: RunLocation } | undefined;
  for (const session of sessions) {
    if (!listed(session)) continue;
    const where = placeOf(session, peerKinds);
    const cwd = normalizedFolder(session.cwd);
    if (!where || !cwd) continue;
    const here = where === "cloud" ? remote.has(cwd) || remote.has(withoutStartPlace(cwd)) : cwd === local;
    if (!here) continue;
    const at = startedAt(session);
    if (!newest || at > newest.at) newest = { at, where };
  }
  return newest?.where;
}
