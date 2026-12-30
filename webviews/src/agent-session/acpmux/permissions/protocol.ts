import { type StringKey, translate } from "../i18n";
import { servesOperation } from "../operations";
import type { AcpmuxRequestName } from "../protocol/generated/methods";
import type * as Wire from "../protocol/generated/types";
import { invalidReply } from "../invalidReply";

export const PERMISSION_GROUP_OPS = {
  groups: "_acpmux/permission_groups",
  respond: "_acpmux/permission_group_respond",
  revoke: "_acpmux/permission_chat_revoke",
} as const satisfies Record<string, AcpmuxRequestName>;

// The wire shapes come from acpmux's protocol registry (protocol/generated); the parsers below
// check a reply against them at runtime.
export type PermissionDecision = Wire.PermissionDecision;
export type PermissionGroupState = Wire.PermissionGroupState;
export type PermissionItemState = Wire.PermissionItemState;
export type PermissionGroupItem = Wire.PermissionGroupItem;
export type PermissionGroup = Wire.PermissionGroup;
export type PermissionCoverage = Wire.PermissionCoverage;
export type PermissionGroupList = Wire.PermissionGroupList;
export type PermissionGroupReceipt = Wire.PermissionGroupReceipt;
export type PermissionChatRevokeReceipt = Wire.PermissionChatRevokeReceipt & { active: false };

export type PermissionClientState = {
  supported: boolean;
  ready: boolean;
  groups: PermissionGroup[];
  chatAllowance: boolean;
  loading: boolean;
  busy: boolean;
  error?: string;
  uncertain?: boolean;
  /// acpmux refuses this reader's group allows, with its reason (`allowRefused` of the read): only
  /// a deny can be given here, so the panel draws no Allow or Always.
  allowRefused?: string;
};

export function supportsPermissionGroups(initialized: unknown): boolean {
  return (
    servesOperation(initialized, PERMISSION_GROUP_OPS.groups) &&
    servesOperation(initialized, PERMISSION_GROUP_OPS.respond) &&
    servesOperation(initialized, PERMISSION_GROUP_OPS.revoke)
  );
}

function record(value: unknown, message: StringKey = "error.invalid.permissionResponse"): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw invalidReply(message);
  return value as Record<string, unknown>;
}

function nonemptyText(value: unknown, field: string): string {
  if (typeof value !== "string" || value.length === 0) throw invalidReply("error.invalid.permissionField", { field });
  return value;
}

function integer(value: unknown, field: string): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0)
    throw invalidReply("error.invalid.permissionField", { field });
  return value;
}

function decision(value: unknown): PermissionDecision {
  if (value !== "allow_once" && value !== "allow_chat" && value !== "deny")
    throw invalidReply("error.invalid.permissionDecision");
  return value;
}

function uniqueDecisions(value: unknown): PermissionDecision[] {
  if (!Array.isArray(value)) throw invalidReply("error.invalid.permissionDecisions");
  const len = value.length;
  const choices: PermissionDecision[] = [];
  let seen = 0;
  let duplicate = false;
  for (let i = 0; i < len; i += 1) {
    const choice = decision(value[i]);
    const bit = choice === "allow_once" ? 1 : choice === "allow_chat" ? 2 : 4;
    if ((seen & bit) !== 0) duplicate = true;
    seen |= bit;
    choices.push(choice);
  }
  if (duplicate) throw invalidReply("error.invalid.permissionDecisions");
  return choices;
}

function group(value: unknown): PermissionGroup {
  const raw = record(value);
  const state = raw.state;
  if (state !== "collecting" && state !== "pending" && state !== "resolved" && state !== "cancelled")
    throw invalidReply("error.invalid.permissionGroupState");
  const rawItems = raw.items;
  if (!Array.isArray(rawItems)) throw invalidReply("error.invalid.permissionGroupItems");
  const items: PermissionGroupItem[] = [];
  for (let i = 0; i < rawItems.length; i += 1) {
    const item = record(rawItems[i], "error.invalid.permissionItem");
    const itemState = item.state;
    if (itemState !== "pending" && itemState !== "resolved" && itemState !== "cancelled")
      throw invalidReply("error.invalid.permissionItemState");
    items.push({
      permissionId: nonemptyText(item.permissionId, "permission id"),
      request: record(item.request, "error.invalid.permissionRequest"),
      state: itemState,
    });
  }
  const selected = raw.decision === null ? null : decision(raw.decision);
  return {
    groupId: nonemptyText(raw.groupId, "group id"),
    sessionId: nonemptyText(raw.sessionId, "session id"),
    turnId: raw.turnId === null ? null : nonemptyText(raw.turnId, "turn id"),
    revision: integer(raw.revision, "revision"),
    state,
    items,
    decisions: uniqueDecisions(raw.decisions),
    decision: selected,
  };
}

export function permissionGroup(value: unknown): PermissionGroup {
  return group(value);
}

export function permissionGroups(value: unknown): PermissionGroupList {
  const raw = record(value);
  const rawGroups = raw.groups;
  if (!Array.isArray(rawGroups)) throw invalidReply("error.invalid.permissionGroups");
  const allowance = record(raw.chatAllowance, "error.invalid.permissionAllowance");
  if (typeof allowance.active !== "boolean" || allowance.expires !== "session_stop_or_daemon_restart")
    throw invalidReply("error.invalid.permissionAllowance");
  const coverage = record(raw.coverage, "error.invalid.permissionCoverage");
  if (
    coverage.label !== "acp_requests_only" ||
    coverage.isolation !== "unverified" ||
    typeof coverage.detail !== "string"
  )
    throw invalidReply("error.invalid.permissionCoverage");
  const batching = record(raw.batching, "error.invalid.permissionBatching");
  let allowRefused: string | undefined;
  if (typeof raw.allowRefused === "string") allowRefused = raw.allowRefused;
  else if (raw.allowRefused !== undefined && raw.allowRefused !== null)
    throw invalidReply("error.invalid.permissionGroups");
  const groups: PermissionGroup[] = [];
  for (let i = 0; i < rawGroups.length; i += 1) groups.push(group(rawGroups[i]));
  const reply: PermissionGroupList = {
    groups,
    chatAllowance: { active: allowance.active, expires: allowance.expires },
    coverage: { label: coverage.label, isolation: coverage.isolation, detail: coverage.detail },
    batching: {
      windowMs: integer(batching.windowMs, "batching"),
      maxItems: integer(batching.maxItems, "batching"),
      maxPendingGroups: integer(batching.maxPendingGroups, "batching"),
      maxReceipts: integer(batching.maxReceipts, "batching"),
    },
  };
  if (allowRefused !== undefined) reply.allowRefused = allowRefused;
  return reply;
}

export function permissionGroupReceipt(value: unknown): PermissionGroupReceipt {
  const raw = record(value);
  if (typeof raw.replayed !== "boolean") throw invalidReply("error.invalid.permissionReceipt");
  return { group: group(raw.group), replayed: raw.replayed };
}

export function permissionChatRevokeReceipt(value: unknown): PermissionChatRevokeReceipt {
  const raw = record(value);
  if (raw.active !== false) throw invalidReply("error.invalid.permissionRevokeReceipt");
  return { active: false };
}

export type PermissionErrorInput = {
  code?: unknown;
  message?: unknown;
  userMessage?: unknown;
  data?: unknown;
  details?: unknown;
  retryable?: unknown;
  origin?: unknown;
};

export class PermissionRpcError extends Error {
  readonly code: string;
  readonly reason?: string;
  readonly details?: unknown;
  readonly retryable?: boolean;
  readonly origin?: "native" | "session_host";
  readonly uncertain: boolean;
  readonly group?: PermissionGroup;

  constructor(input: PermissionErrorInput | string, fallbackMessage?: string) {
    const raw: PermissionErrorInput = typeof input === "string" ? { code: input, message: fallbackMessage } : input;
    const data = raw.data && typeof raw.data === "object" ? (raw.data as Record<string, unknown>) : undefined;
    const details = raw.details ?? data?.details;
    const reason =
      (data && typeof data.reason === "string" && data.reason) ||
      (details && typeof details === "object" && typeof (details as { reason?: unknown }).reason === "string"
        ? (details as { reason: string }).reason
        : undefined);
    super(
      typeof raw.userMessage === "string"
        ? raw.userMessage
        : typeof raw.message === "string"
          ? raw.message
          : typeof data?.message === "string"
            ? data.message
            : translate("error.permissionFailed"),
    );
    this.name = "PermissionRpcError";
    this.code =
      typeof raw.code === "string" ? raw.code : typeof raw.code === "number" ? String(raw.code) : "operation.failed";
    this.reason = reason;
    this.details = details;
    this.retryable = typeof raw.retryable === "boolean" ? raw.retryable : undefined;
    this.origin = raw.origin === "native" || raw.origin === "session_host" ? raw.origin : undefined;
    this.uncertain =
      this.code === "mutation.indeterminate" || (this.origin === "native" && this.code === "native.timed_out");
    if (data?.group !== undefined) {
      try {
        this.group = permissionGroup(data.group);
      } catch {
        /* A malformed recovery snapshot is never trusted. */
      }
    }
  }
}
