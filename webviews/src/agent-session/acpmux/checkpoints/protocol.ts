import { type StringKey, translate } from "../i18n";
import { invalidReply } from "../invalidReply";
export const CHECKPOINT_OPS = {
  create: "git.checkpoint.create",
  get: "git.checkpoint.get",
  list: "git.checkpoint.list",
  pin: "git.checkpoint.pin",
  unpin: "git.checkpoint.unpin",
} as const;

export type CheckpointTarget = {
  cwd: string;
  sessionId?: string;
  hostKind?: "local" | "cloud";
  [key: string]: unknown;
};
export type Checkpoint = {
  checkpoint_id: string;
  repository_id: string;
  worktree_id: string;
  ref: string;
  object_id: string;
  revision: string;
  complete: boolean;
  skipped: Array<{ path: string; code: string; bytes?: number }>;
  skipped_total: number;
  created_at: string;
  expires_at: string | null;
  base: { head: string | null; branch: string | null; detached: boolean };
  coverage: { included: number; omitted: number; unavailable: number };
  included: { tracked: number; untracked: number; staged_entries: number };
  bytes: { logical: number; newly_stored: number };
  limits: { max_bytes: number; max_files: number; max_untracked_file_bytes: number };
  pins: Array<{ pin_id: string; reason: string }>;
};
export type CheckpointCandidate = { path: string; bytes: number; eligible: boolean; reason?: string };
export type CheckpointLimits = { max_bytes: number; max_files: number; max_untracked_file_bytes: number };
export type CheckpointList = {
  repository_id: string;
  worktree_id: string;
  checkpoints: Checkpoint[];
  next_cursor: string | null;
  candidates?: CheckpointCandidate[];
  limits: CheckpointLimits;
};
export type MutationEnvelope<T> = { result: T; revision: string; replayed: boolean };
export type CheckpointCapability = { checkpoints: boolean };

function object(value: unknown, message: StringKey = "error.invalid.checkpointResponse"): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw invalidReply(message);
  return value as Record<string, unknown>;
}
function text(value: unknown, field: string): string {
  if (typeof value !== "string" || value.length === 0) throw invalidReply("error.invalid.checkpointField", { field });
  return value;
}
function nonnegative(value: unknown, field: string): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0)
    throw invalidReply("error.invalid.checkpointField", { field });
  return value;
}
function isValidRevision(value: string): boolean {
  const len = value.length;
  if (len === 0) return false;
  const first = value.charCodeAt(0);
  if (first === 48) return len === 1;
  if (first < 49 || first > 57) return false;
  for (let i = 1; i < len; i += 1) {
    const code = value.charCodeAt(i);
    if (code < 48 || code > 57) return false;
  }
  return true;
}

function revision(value: unknown): string {
  if (typeof value !== "string" || !isValidRevision(value)) throw invalidReply("error.invalid.checkpointRevision");
  return value;
}
function limits(value: unknown): CheckpointLimits {
  const raw = object(value);
  return {
    max_bytes: nonnegative(raw.max_bytes, "limits"),
    max_files: nonnegative(raw.max_files, "limits"),
    max_untracked_file_bytes: nonnegative(raw.max_untracked_file_bytes, "limits"),
  };
}
function checkpoint(value: unknown): Checkpoint {
  const raw = object(value);
  const base = object(raw.base);
  const coverage = object(raw.coverage);
  const included = object(raw.included);
  const bytes = object(raw.bytes);
  if (
    typeof raw.complete !== "boolean" ||
    (raw.expires_at !== null && typeof raw.expires_at !== "string") ||
    typeof base.detached !== "boolean"
  )
    throw invalidReply("error.invalid.checkpointResponse");
  if (base.head !== null && typeof base.head !== "string") throw invalidReply("error.invalid.checkpointBase");
  if (base.branch !== null && typeof base.branch !== "string") throw invalidReply("error.invalid.checkpointBase");
  if (!Array.isArray(raw.skipped)) throw invalidReply("error.invalid.checkpointSkipAccounting");
  const skippedTotal = nonnegative(raw.skipped_total, "skipped_total");
  const rawSkipped = raw.skipped;
  const skippedLen = rawSkipped.length;
  if (skippedLen > skippedTotal) throw invalidReply("error.invalid.checkpointSkipAccounting");
  const skipped: Array<{ path: string; code: string; bytes?: number }> = [];
  for (let i = 0; i < skippedLen; i += 1) {
    const item = object(rawSkipped[i]);
    const skipPath = text(item.path, "skip");
    const skipCode = text(item.code, "skip");
    skipped.push(
      item.bytes !== undefined
        ? { path: skipPath, code: skipCode, bytes: nonnegative(item.bytes, "skip bytes") }
        : { path: skipPath, code: skipCode },
    );
  }
  const checkpointId = text(raw.checkpoint_id, "id");
  const repositoryId = text(raw.repository_id, "repository");
  const worktreeId = text(raw.worktree_id, "worktree");
  const ref = text(raw.ref, "ref");
  const objectId = text(raw.object_id, "object");
  const rev = revision(raw.revision);
  const createdAt = text(raw.created_at, "created_at");
  const covIncluded = nonnegative(coverage.included, "coverage");
  const covOmitted = nonnegative(coverage.omitted, "coverage");
  const covUnavailable = nonnegative(coverage.unavailable, "coverage");
  const incTracked = nonnegative(included.tracked, "included");
  const incUntracked = nonnegative(included.untracked, "included");
  const incStaged = nonnegative(included.staged_entries, "included");
  const bytesLogical = nonnegative(bytes.logical, "bytes");
  const bytesStored = nonnegative(bytes.newly_stored, "bytes");
  const parsedLimits = limits(raw.limits);
  if (!Array.isArray(raw.pins)) throw invalidReply("error.invalid.checkpointPins");
  const rawPins = raw.pins;
  const pinsLen = rawPins.length;
  const pins: Array<{ pin_id: string; reason: string }> = [];
  for (let i = 0; i < pinsLen; i += 1) {
    const item = object(rawPins[i]);
    pins.push({ pin_id: text(item.pin_id, "pin"), reason: text(item.reason, "pin") });
  }
  return {
    checkpoint_id: checkpointId,
    repository_id: repositoryId,
    worktree_id: worktreeId,
    ref,
    object_id: objectId,
    revision: rev,
    complete: raw.complete,
    skipped,
    skipped_total: skippedTotal,
    created_at: createdAt,
    expires_at: raw.expires_at,
    base: { head: base.head as string | null, branch: base.branch as string | null, detached: base.detached },
    coverage: {
      included: covIncluded,
      omitted: covOmitted,
      unavailable: covUnavailable,
    },
    included: {
      tracked: incTracked,
      untracked: incUntracked,
      staged_entries: incStaged,
    },
    bytes: { logical: bytesLogical, newly_stored: bytesStored },
    limits: parsedLimits,
    pins,
  };
}

/** v1.1 capability negotiation is an injectable native call, not a runtime catalog read. */
export function supportsCheckpointCapability(value: unknown): boolean {
  return !!value && typeof value === "object" && (value as { checkpoints?: unknown }).checkpoints === true;
}

export function checkpointRecord(value: unknown): Checkpoint {
  return checkpoint(value);
}
export function checkpointList(value: unknown): CheckpointList {
  const raw = object(value);
  if (!Array.isArray(raw.checkpoints) || (raw.next_cursor !== null && typeof raw.next_cursor !== "string"))
    throw invalidReply("error.invalid.checkpointList");
  const repositoryId = text(raw.repository_id, "repository");
  const worktreeId = text(raw.worktree_id, "worktree");
  const rawCheckpoints = raw.checkpoints;
  const cpLen = rawCheckpoints.length;
  const checkpoints: Checkpoint[] = [];
  for (let i = 0; i < cpLen; i += 1) checkpoints.push(checkpoint(rawCheckpoints[i]));
  const result: CheckpointList = {
    repository_id: repositoryId,
    worktree_id: worktreeId,
    checkpoints,
    next_cursor: raw.next_cursor as string | null,
    limits: limits(raw.limits),
  };
  if (raw.candidates !== undefined) {
    if (!Array.isArray(raw.candidates)) throw invalidReply("error.invalid.checkpointCandidates");
    const rawCandidates = raw.candidates;
    const candLen = rawCandidates.length;
    const candidates: CheckpointCandidate[] = [];
    for (let i = 0; i < candLen; i += 1) {
      const item = object(rawCandidates[i]);
      if (typeof item.eligible !== "boolean") throw invalidReply("error.invalid.checkpointCandidate");
      const candPath = text(item.path, "candidate");
      const candBytes = nonnegative(item.bytes, "candidate bytes");
      candidates.push(
        item.reason !== undefined
          ? { path: candPath, bytes: candBytes, eligible: item.eligible, reason: text(item.reason, "candidate reason") }
          : { path: candPath, bytes: candBytes, eligible: item.eligible },
      );
    }
    result.candidates = candidates;
  }
  return result;
}
export function mutationEnvelope<T>(value: unknown): MutationEnvelope<T> {
  const raw = object(value);
  if (typeof raw.replayed !== "boolean") throw invalidReply("error.invalid.checkpointMutation");
  return { result: raw.result as T, revision: revision(raw.revision), replayed: raw.replayed };
}

export type CheckpointErrorCode =
  | "resource.not_found"
  | "idempotency.conflict"
  | "operation.unsupported"
  | "revision.conflict"
  | "mutation.indeterminate"
  | "validation.invalid"
  | "operation.failed";
export class CheckpointRpcError extends Error {
  readonly code: CheckpointErrorCode | string;
  readonly reason?: string;
  readonly details?: unknown;
  readonly retryable?: boolean;
  readonly origin?: "native" | "session_host";
  readonly uncertain: boolean;
  constructor(
    input:
      | { code?: unknown; userMessage?: unknown; details?: unknown; retryable?: unknown; origin?: unknown }
      | CheckpointErrorCode,
    message?: string,
    reason?: string,
  ) {
    const isCode = typeof input === "string";
    const rawCode = isCode ? input : input.code;
    const rawUserMessage = isCode ? message : input.userMessage;
    const rawDetails = isCode ? undefined : input.details;
    const rawRetryable = isCode ? undefined : input.retryable;
    const rawOrigin = isCode ? undefined : input.origin;
    super(
      typeof rawUserMessage === "string"
        ? rawUserMessage
        : (message ?? String(rawCode ?? translate("error.requestFailed"))),
    );
    this.name = "CheckpointRpcError";
    this.code = typeof rawCode === "string" ? rawCode : "operation.failed";
    this.reason =
      reason ??
      (rawDetails && typeof rawDetails === "object" && typeof (rawDetails as { reason?: unknown }).reason === "string"
        ? (rawDetails as { reason: string }).reason
        : undefined);
    this.details = rawDetails;
    this.retryable = typeof rawRetryable === "boolean" ? rawRetryable : undefined;
    this.origin = rawOrigin === "native" || rawOrigin === "session_host" ? rawOrigin : undefined;
    this.uncertain =
      this.code === "mutation.indeterminate" ||
      (this.origin === "native" ? this.code === "native.timed_out" : this.origin === undefined);
  }
}
