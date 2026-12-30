// What the chat waits on the person for, when it waits on them (App.tsx): the folder's trust
// question, a permission ask, a secret or a question card above the composer. The running turn's
// line says so ("Waiting for you: trust this folder?") instead of "Thinking" or a ticking clock,
// so nobody waits on an agent that waits on them (Leo, 2026-10-21: "Thinking" that never ends while
// the trust question sat out of sight). A quiet model is never one of these: the turn reads
// Thinking (Leo, 2026-11-03, on "No response from the model yet": "this is worse than just showing
// thinking... don't show no response from model").
import { createContext } from "react";
import type { FolderTrustAsk } from "../useFolderTrustAsk";
import type { StringKey } from "../i18n";
import type { PermissionGroupState } from "../permissions/protocol";

export type WaitingOn = "trust" | "trustRemote" | "permission" | "secret" | "question";

export const WaitingOnContext = createContext<WaitingOn | undefined>(undefined);

/// The line's words for each wait.
export const WAITING_LABEL: Record<WaitingOn, StringKey> = {
  trust: "turn.waiting.trust",
  trustRemote: "turn.waiting.trustRemote",
  permission: "turn.waiting.permission",
  secret: "turn.waiting.secret",
  question: "turn.waiting.question",
};

/// The first ask the person must answer, in the order the bottom stack shows them: the trust
/// question heads it, the chat's other asks under it.
export function waitingOn(asks: {
  trust?: FolderTrustAsk;
  permission: boolean;
  secret: boolean;
  question: boolean;
}): WaitingOn | undefined {
  const trust = asks.trust?.state;
  if (trust === "ask" || trust === "failed") return "trust";
  if (trust === "remote") return "trustRemote";
  if (asks.permission) return "permission";
  if (asks.secret) return "secret";
  if (asks.question) return "question";
  return undefined;
}

/// The chat's asks as App.tsx has them, read as the line's wait. Only open asks count (answered
/// permission groups stay listed as receipts; a card at work asks nothing), and trust only while no
/// turn runs: it holds new prompts, not a turn already going. acpmux sends an agent's question (AskUserQuestion, Codex
/// user input) as a permission request, so the pending ask that carries one is a question, never
/// "allow this?" (Leo, 2026-10-21, in a Full access chat).
export function chatWaitsOn(chat: {
  trust?: FolderTrustAsk;
  isWorking: boolean;
  /// The pending ask on the chat's own card, when one is open: a tool's permission, or a question
  /// when it carries one (direct.ts `permissionFromMessage`, question/model.ts `questionFromPermission`).
  individualPermission?: { question?: unknown };
  permissionGroups?: readonly { state: PermissionGroupState }[];
  secret: boolean;
  cards: readonly { state: string }[];
}): WaitingOn | undefined {
  if (!chat.isWorking) {
    const trust = chat.trust?.state;
    if (trust === "ask" || trust === "failed") return "trust";
    if (trust === "remote") return "trustRemote";
  }
  const ask = chat.individualPermission;
  const asksQuestion = ask?.question !== undefined;
  if (ask !== undefined && !asksQuestion) return "permission";
  const groups = chat.permissionGroups;
  if (groups) {
    for (let i = 0; i < groups.length; i += 1) {
      const state = groups[i]!.state;
      if (state === "pending" || state === "collecting") return "permission";
    }
  }
  if (chat.secret) return "secret";
  if (asksQuestion) return "question";
  const cards = chat.cards;
  for (let i = 0; i < cards.length; i += 1) {
    if (cards[i]!.state === "ask") return "question";
  }
  return undefined;
}
