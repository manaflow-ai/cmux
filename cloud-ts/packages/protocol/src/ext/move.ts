import type { AgentKind, MachineSize, ThreadInfo } from "../index.ts";
import type { ModelCredentials } from "./model-route.ts";

// Move to Cloud / Bring Back / AutoCloud. A "chat" here is one harness session that can run in
// two places: on the person's computer ("local") or on a Cloud machine ("cloud"). Only one
// place runs it at a time; `epoch` goes up on every change of place.

export const MOVE_NS = "move";

/** Where a chat should run: on this computer, wherever the computer is awake, or in Cloud. */
export type MovePolicy = "here" | "auto" | "cloud";
export type MovePlace = "local" | "cloud";

export type MoveChat = {
  id: string; // mv_…
  agent: AgentKind;
  /** The harness's own session id. It names the transcript and is what session/load resumes. */
  agentSessionId: string;
  title: string;
  threadId: string | null; // the Cloud thread, once the chat has been in Cloud
  policy: MovePolicy;
  place: MovePlace;
  epoch: number;
  ownerId: string | null;
  teamId: string | null;
  /** The folder on the person's computer, as the last Move to Cloud reported it. */
  localCwd: string | null;
  hostId: string | null; // the computer that holds (or last held) the chat
  /** True when a copy of the local state is stored and Cloud can take the chat over from it. */
  hasCheckpoint: boolean;
  updatedAt: number;
};

/** A file stored as content-addressed chunks (sha256 hex of each chunk, in order). */
export type BlobRef = { size: number; chunks: string[] };

export const MOVE_CHUNK_BYTES = 1024 * 1024;
export const MOVE_MAX_BYTES = 512 * 1024 * 1024;

/**
 * The working tree as three commits: the checked-out commit, the staged index and the files
 * on disk (tracked changes plus untracked files that .gitignore does not exclude). `bundle`
 * holds the objects the other side lacks; it is null when it already has all three.
 */
export type MoveGit = {
  branch: string | null; // null: detached HEAD
  head: string;
  index: string;
  worktree: string;
  /** Tree of `worktree`: equal trees mean equal files, whatever the commit ids are. */
  tree: string;
  bundle: BlobRef | null;
  /** Untracked files left out (they look like secrets, or are too big). */
  skipped: string[];
};

export type MoveTranscriptFile = {
  /** "session": the session's own file. "aux": a file under the session's side folder. */
  kind: "session" | "aux";
  /** Path below the harness's folder for this session; rebuilt for the new cwd on restore. */
  rel: string;
  blob: BlobRef;
};

export type MoveManifest = {
  v: 1;
  agent: AgentKind;
  agentSessionId: string;
  repoName: string;
  /** The session's folder below the repository's top ("" when it is the top). */
  subdir: string;
  git: MoveGit;
  transcript: MoveTranscriptFile[];
};

/** What the client should do for a chat now. */
export type MoveAction = {
  chatId: string;
  threadId: string | null;
  action: "move_to_cloud" | "bring_back" | "wait_turn_end" | "stop_local" | "none";
  reason: string;
};

// ---- HTTP bodies ----
export type RegisterChatRequest = { agent: AgentKind; agentSessionId: string; title?: string; policy?: MovePolicy; localCwd?: string; hostId?: string };
export type ToCloudRequest = {
  manifest: MoveManifest;
  /** false: only store the copy (a checkpoint Cloud can take over from). Default true. */
  activate?: boolean;
  size?: MachineSize;
  machineId?: string;
  model?: string;
  /** Sent as the first prompt once the session is loaded (e.g. to continue a cut turn). */
  prompt?: string;
  localCwd?: string;
  hostId?: string;
  /**
   * The person's own model login for the chat's agent, as a thread start carries it (model-route.ts): kept in the
   * control plane's memory for the thread, never on the machine. Without it a moved chat on a backend with no
   * team model route had nothing to run on.
   */
  credentials?: ModelCredentials;
};
export type ToCloudResponse = { chat: MoveChat; thread: ThreadInfo | null };
export type BackBeginRequest = { haves: string[]; interrupt?: boolean };
export type BackBeginResponse = { transferId: string; manifest: MoveManifest; chat: MoveChat };
export type BackCommitRequest = { transferId: string };
export type PresenceRequest = {
  hostId: string;
  state: "awake" | "sleeping";
  /** Local chats and whether each has work in progress (a running turn or a queued prompt). */
  chats?: { id: string; working?: boolean }[];
};
export type PresenceResponse = { leaseMs: number; renewMs: number; actions: MoveAction[] };

/** A terminal readiness probe run on the target machine before the local harness is stopped. */
export type ReadyRequest = { agent: AgentKind; size?: MachineSize; machineId?: string };
export type ReadyResponse = { machineId: string; agent: AgentKind };

// ---- control plane <-> machine (Ext bodies, ns "move") ----
export type MachineReadyRequest = { agent: AgentKind; cwd?: string };
export type MachineReadyResponse =
  | { ok: true; agent: AgentKind; cwd: string }
  | { ok: false; code: string; message: string; details?: Record<string, unknown> };

export type MachineHavesRequest = { chatId: string };
export type MachineHavesResponse = { haves: string[] };
/**
 * `reportAt`: somebody waits for this load, and wants to hear where it is at these moments (ms from now), see
 * MachineLoadReport. Absent when nobody waits: then the machine says nothing.
 */
export type MachineRestoreRequest = { chatId: string; sessionId: string; manifest: MoveManifest; skipUserTurns: number; reportAt?: number[] };
/** The steps of a moved chat's load on its machine, in order. Each names what is done; the next one is under way. */
export const MOVE_LOAD_STEPS = ["restoring", "files_unpacked", "program_started", "program_answered", "load_requested", "session_loaded"] as const;
export type MoveLoadStep = (typeof MOVE_LOAD_STEPS)[number];
/** machine -> control plane, type "load": fixed words and numbers only, never text, a path or a name. */
export type MachineLoadReport = {
  sessionId: string;
  step: MoveLoadStep;
  atMs: number; // since the machine was asked
  inStepMs: number;
  /** Since the harness process last printed anything; null when it has not, or is not there yet. */
  outputAgoMs: number | null;
};
export type MachineRestoreResponse = { cwd: string; backupRef: string | null };
export type MachineExportRequest = { chatId: string; sessionId: string; haves: string[] };
export type MachineExportResponse = { manifest: MoveManifest };
export type MachineReleaseRequest = { chatId: string; sessionId: string };

// ---- control plane -> clients (Ext, ns "move") ----
/** type "chat": a chat's record changed. type "action": something for the client to do. */
export type MoveChatNotice = { chat: MoveChat };
export type MoveActionNotice = MoveAction;
