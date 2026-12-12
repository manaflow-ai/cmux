// RFD 0170's shared documents as acpmux answers them (cmux-team-messaging doc_store.rs, served by
// acpmux server/team_docs.rs as `_acpmux/team/docs` and `_acpmux/team/doc`). Rust decides every
// role, action and order; a page says what its viewer may do (`canAccept`, `isOwner`, ...). This
// file only narrows the JSON to the fields the pane draws and names why there is no answer.
import { directoryReason, type DirectoryReason } from "./teamDirectoryModel";

export type DocRole = "view" | "suggest" | "edit";
export type DocRow = {
  id: string;
  title: string;
  spaceId: string;
  threadId?: string;
  sessionId?: string;
  rfdDraft: boolean;
  role: DocRole;
  revision: number;
  pending: number;
  viewers: number;
};
export type TextEdit = { at: number; delete: number; insert: string };
export type SuggestionRow = {
  id: string;
  authorId: string;
  authorName: string;
  baseRevision: number;
  edit: TextEdit;
  /// The text the edit replaces; unset when stale.
  replaces?: string;
  stale: boolean;
  canAccept: boolean;
  canReject: boolean;
  canWithdraw: boolean;
};
export type DocViewer = { principalId: string; kind: string; name: string; role: DocRole; connections: number };
export type AccessRequest = { principalId: string; name: string; requestedAt: number };
export type GrantRow = { principalId: string; name: string; role: DocRole };
export type PrPlan = { repo: string; path: string; suggestionId: string; revision: number };
export type DocPage = {
  access: "open";
  id: string;
  title: string;
  rfdDraft: boolean;
  ownerName: string;
  revision: number;
  role: DocRole;
  /// Unset when the call named this revision as the one the view has.
  body?: string;
  isOwner: boolean;
  canSuggest: boolean;
  suggestions: SuggestionRow[];
  viewers: DocViewer[];
  requests: AccessRequest[];
  grants: GrantRow[];
  prPlan?: PrPlan;
};
export type LockedPage = { access: "locked"; id: string; title: string; canRequest: boolean; requested: boolean };
export type DocAnswer = DocPage | LockedPage;

/// The docs' extra reasons beside the directory's (doc_store.rs `DocStoreError::reason`).
export type DocReason = DirectoryReason | "stale" | "refused";
const STALE = new Set(["doc_stale"]);

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" ? (value as Record<string, unknown>) : undefined;
const list = <T>(value: unknown): T[] => (Array.isArray(value) ? (value as T[]) : []);

/// Why a document call failed: the directory's reasons, then a stale base or another refusal.
export function docReason(error: unknown): DocReason {
  const reason = record(record(error)?.data)?.reason;
  if (typeof reason === "string" && STALE.has(reason)) return "stale";
  if (typeof reason === "string" && reason.startsWith("doc_")) {
    return reason === "doc_not_visible" ? "notVisible" : "refused";
  }
  return directoryReason(error);
}

export function readDocs(value: unknown): DocRow[] | undefined {
  const v = record(value);
  return v && Array.isArray(v.docs) ? list<DocRow>(v.docs) : undefined;
}

/// One `team/doc` answer; a page without a body keeps `previous`'s (the poll named its revision).
export function readDoc(value: unknown, previous?: DocAnswer): DocAnswer | undefined {
  const v = record(value);
  if (!v || typeof v.id !== "string") return undefined;
  if (v.access === "locked") {
    return {
      access: "locked",
      id: v.id,
      title: String(v.title ?? ""),
      canRequest: v.canRequest === true,
      requested: v.requested === true,
    };
  }
  if (v.access !== "open") return undefined;
  const kept = previous?.access === "open" && previous.id === v.id ? previous.body : undefined;
  const body = typeof v.body === "string" ? v.body : kept;
  const prPlan = record(v.prPlan) as PrPlan | undefined;
  return {
    access: "open",
    id: v.id,
    title: String(v.title ?? ""),
    rfdDraft: record(v.kind)?.kind === "rfdDraft",
    ownerName: String(v.ownerName ?? ""),
    revision: Number(v.revision ?? 0),
    role: v.role as DocRole,
    ...(body !== undefined ? { body } : {}),
    isOwner: v.isOwner === true,
    canSuggest: v.canSuggest === true,
    suggestions: list<SuggestionRow>(v.suggestions),
    viewers: list<DocViewer>(v.viewers),
    requests: list<AccessRequest>(v.requests),
    grants: list<GrantRow>(v.grants),
    ...(prPlan ? { prPlan } : {}),
  };
}
