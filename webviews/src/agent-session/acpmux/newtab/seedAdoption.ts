// A prewarmed spare page adopted by a new chat that has a seed (New Agent Chat's folder, a draft, a
// prompt; AgentPaneSeedAdopter.swift). A chat gets its seed with its page's handshake, and the
// spare's handshake is past: the host sends what that chat's own `ready` reply would have carried
// (the seed, its start folder, the folder's GitHub repository) in one event, and the page leaves New
// Tab and becomes that chat in the event's own render, as it does for an existing chat
// (adoption.ts `SESSION_ADOPT_EVENT`).
import { useEffect } from "react";
import { flushSync } from "react-dom";
import type { ComposerAttachment } from "../attachments";
import { composerDraft } from "../composerDraft";

export const SEED_ADOPT_EVENT = "acpmux-seed-adopt";

/// What the adopted new chat starts from, by the names its handshake has (AgentPaneHandshake.swift):
/// its folder (none: the chat has no folder yet), the composer's first text, the prompt that goes by
/// itself with its attachments and single-use ticket, the harness, model and effort it starts on,
/// whether it offers Choose Folder, and the folder's GitHub repository.
export type SeedAdoption = {
  cwd?: string;
  draft?: string;
  prompt?: string;
  promptAttachments?: ComposerAttachment[];
  promptTicket?: { promptId: string; ticket: string };
  harness?: string;
  model?: string;
  effort?: string;
  chooseFolder: boolean;
  githubRepository?: string;
};

function text(value: unknown): string | undefined {
  return typeof value === "string" && value ? value : undefined;
}

/// The adoption an event's detail carries; undefined when it is no object (nothing was handed).
/// A seed with no field is an adoption too: a new chat with no folder and an empty composer.
export function seedAdoption(detail: unknown): SeedAdoption | undefined {
  if (typeof detail !== "object" || detail === null || Array.isArray(detail)) return undefined;
  const host = detail as Record<string, unknown>;
  const out: SeedAdoption = { chooseFolder: host.chooseFolder === true };
  const cwd = text(host.cwd);
  if (cwd) out.cwd = cwd;
  const draft = composerDraft(host.draft);
  if (draft) out.draft = draft;
  const prompt = composerDraft(host.prompt);
  if (prompt) out.prompt = prompt;
  const attachments =
    Array.isArray(host.promptAttachments) && host.promptAttachments.length > 0
      ? (host.promptAttachments as ComposerAttachment[])
      : undefined;
  if (attachments) out.promptAttachments = attachments;
  const ticket = host.promptTicket as { promptId?: unknown; ticket?: unknown } | null | undefined;
  // A ticket belongs to the prompt it was issued for (cx-k21v gap 4): none without one.
  if ((prompt || attachments) && typeof ticket?.promptId === "string" && typeof ticket.ticket === "string") {
    out.promptTicket = { promptId: ticket.promptId, ticket: ticket.ticket };
  }
  const harness = text(host.harness);
  if (harness) out.harness = harness;
  const model = text(host.model);
  if (model) out.model = model;
  const effort = text(host.effort);
  if (effort) out.effort = effort;
  const githubRepository = text(host.githubRepository);
  if (githubRepository) out.githubRepository = githubRepository;
  return out;
}

/// Calls `onAdopt` with each seed adopt event, rendered inside the event so the next frame never
/// draws New Tab again and the page's paint report (`pane.painted`) is the chat's.
export function useSeedAdoption(onAdopt: (seed: SeedAdoption) => void): void {
  useEffect(() => {
    const handle = (event: Event) => {
      const seed = seedAdoption((event as CustomEvent).detail);
      if (seed) flushSync(() => onAdopt(seed));
    };
    window.addEventListener(SEED_ADOPT_EVENT, handle);
    return () => window.removeEventListener(SEED_ADOPT_EVENT, handle);
  }, [onAdopt]);
}
