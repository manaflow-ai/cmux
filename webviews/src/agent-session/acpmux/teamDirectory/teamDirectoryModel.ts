// RFD 0170's team directory as acpmux answers it (cmux-team-messaging navigator.rs, picker.rs,
// session_info.rs, serialized by acpmux server/team_directory.rs). Rust builds, filters, orders and
// counts every answer; this file only narrows the JSON to the fields the pane draws and names why
// there is no answer. No ordering, matching or permission logic lives here.
import { isOlderDaemon } from "../queue/queueModel";

export type RefKey = { kind: string; source: string; id: string };
/// cmux-sync presence.rs `Status`.
export type PresenceStatus = "active" | "idle" | "away";

export type TeamRow = { id: string; name: string; current: boolean; unread: number };
export type LiveRow = { principalId: string; name: string; status: PresenceStatus; working: boolean };
export type SpaceRow = {
  id: string;
  title: string;
  kind: string;
  unread: number;
  open: number;
  /// A preview: at most 8 live rows each, by name (navigator.rs LIVE_PREVIEW).
  people: LiveRow[];
  agents: LiveRow[];
  /// How many are live in all; unset from an acpmux that listed every live row.
  peopleLive?: number;
  agentsLive?: number;
};
export type Hit = { kind: string; label: string; id: string; open?: RefKey; detail?: string };
export type Navigator = { teams: TeamRow[]; spaces: SpaceRow[]; hits: Hit[] };

export type Candidate = {
  kind: string;
  id: string;
  label: string;
  handle?: string;
  spaceId?: string;
  mode: string;
  wakeAllowed: boolean;
  owner?: string;
  harness?: string;
  sessionId?: string;
  status?: PresenceStatus;
  working: boolean;
};
export type Picked = { resolved: string[]; candidates: Candidate[] };

export type ParticipantRow = {
  principalId: string;
  kind: string;
  name: string;
  standing: string;
  status?: PresenceStatus | null;
  working: boolean;
  owner?: string;
  harness?: string;
};
export type ThreadLink = { key: RefKey; subject: string; spaceTitle: string; state: string };
export type RfdLink = { key: RefKey; label: string; title: string };
export type SessionAction =
  | { action: "openThread"; target: RefKey }
  | { action: "openRfd"; target: RefKey }
  | { action: "joinRoom"; sessionId: string }
  | { action: "copyLink"; link: string };
export type SessionInfoAnswer = {
  session: RefKey;
  teamName: string;
  spaceTitle?: string;
  standing: string;
  people: ParticipantRow[];
  agents: ParticipantRow[];
  threads: ThreadLink[];
  rfds: RfdLink[];
  currentAsk?: { excerpt: string; author: string } | null;
  actions: SessionAction[];
};

/// Why a read has no answer: team messaging is off, the hub has not sent the address book yet, this
/// connection is not in the directory, the target is not visible, an older acpmux, or another failure.
export type DirectoryReason = "off" | "notReady" | "unknownViewer" | "notVisible" | "older" | "failed";
export type DirectoryResult<T> = { kind: "ready"; value: T } | { kind: "none"; reason: DirectoryReason };

const TEAM_MESSAGING_OFF_RE = /team messaging is off/i;

function knownReason(reason: unknown): DirectoryReason | undefined {
  switch (reason) {
    case "team_messaging_disabled":
      return "off";
    case "team_directory_unavailable":
      return "notReady";
    case "team_directory_unknown_viewer":
      return "unknownViewer";
    case "team_directory_not_visible":
      return "notVisible";
    default:
      return undefined;
  }
}

/// A failed read's reason, from the RPC error's `data.reason` (server/team_directory.rs) or message.
export function directoryReason(error: unknown): DirectoryReason {
  if (isOlderDaemon(error)) return "older";
  if (error !== null && typeof error === "object") {
    const obj = error as Record<string, unknown>;
    const data = obj.data;
    if (data !== null && typeof data === "object") {
      const mapped = knownReason((data as Record<string, unknown>).reason);
      if (mapped !== undefined) return mapped;
    }
    const message = error instanceof Error ? error.message : obj.message;
    if (typeof message === "string" && message.length >= 21 && TEAM_MESSAGING_OFF_RE.test(message)) return "off";
  }
  return "failed";
}

const list = <T>(value: unknown): T[] => (Array.isArray(value) ? (value as T[]) : []);

export function readNavigator(value: unknown): Navigator | undefined {
  if (value === null || typeof value !== "object") return undefined;
  const v = value as Record<string, unknown>;
  const rawSpaces = v.spaces;
  if (!Array.isArray(rawSpaces)) return undefined;
  const len = rawSpaces.length;
  let spaces: SpaceRow[] | undefined;
  for (let index = 0; index < len; index += 1) {
    const s = rawSpaces[index] as Record<string, unknown>;
    const hasPeople = Array.isArray(s.people);
    const hasAgents = Array.isArray(s.agents);
    if (!hasPeople || !hasAgents) {
      if (spaces === undefined) spaces = (rawSpaces as SpaceRow[]).slice(0, index);
      spaces.push({
        ...(s as unknown as SpaceRow),
        people: hasPeople ? (s.people as LiveRow[]) : [],
        agents: hasAgents ? (s.agents as LiveRow[]) : [],
      });
    } else if (spaces !== undefined) {
      spaces.push(s as unknown as SpaceRow);
    }
  }
  return {
    teams: list<TeamRow>(v.teams),
    spaces: spaces ?? (rawSpaces as SpaceRow[]),
    hits: list<Hit>(v.hits),
  };
}

export function readPicked(value: unknown): Picked | undefined {
  if (value === null || typeof value !== "object") return undefined;
  const v = value as Record<string, unknown>;
  if (!Array.isArray(v.candidates)) return undefined;
  return { resolved: list<string>(v.resolved), candidates: v.candidates as Candidate[] };
}

export function readSessionInfo(value: unknown): SessionInfoAnswer | undefined {
  if (value === null || typeof value !== "object") return undefined;
  const v = value as Record<string, unknown>;
  if (!v.session || typeof v.session !== "object") return undefined;
  if (
    Array.isArray(v.people) &&
    Array.isArray(v.agents) &&
    Array.isArray(v.threads) &&
    Array.isArray(v.rfds) &&
    Array.isArray(v.actions)
  ) {
    return v as unknown as SessionInfoAnswer;
  }
  return {
    ...(v as unknown as SessionInfoAnswer),
    people: list<ParticipantRow>(v.people),
    agents: list<ParticipantRow>(v.agents),
    threads: list<ThreadLink>(v.threads),
    rfds: list<RfdLink>(v.rfds),
    actions: list<SessionAction>(v.actions),
  };
}
