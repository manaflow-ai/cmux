import { incomingPrompt, type IncomingContext } from "../conversation/incomingMessage";
import { recordedPromptParts } from "../inlinePrompt";
import { promptImages } from "./queue";
import type { EventRecord } from "./records";
import { offerResult } from "./sessionUpdates";

/// Prefixes Claude Code queues by itself without `_meta.provenance` (`adopt_replay.rs` `HARNESS_QUEUED`).
const HARNESS_QUEUED = ["<task-notification>", "<agent-message", "<cross-session-message"] as const;

/// Whether a logged `user_message` steer (`msg.steer === true`) was typed by the person, matching
/// Rust `prompt_provenance::persons_prompt_record` and `direct.ts` blank/untyped filtering.
/// Pass `raw: true` for full transcript records (`turnPreviews.ts`) so blank textless steers
/// without attachments are omitted; pass `raw: false` for prompt-index entries (where
/// `prompt_index_msg` strips `images`/`inlineParts` and marks non-person prompts `others: true`).
export function isPersonSteerEvent(
  event: EventRecord,
  options?: { raw?: boolean; context?: IncomingContext },
): boolean {
  return event.msg?.steer === true && isPersonPromptEvent(event, options);
}

export function isPersonPromptEvent(
  event: EventRecord,
  options?: { raw?: boolean; context?: IncomingContext },
): boolean {
  if (event.dir !== "mux" || event.kind !== "user_message" || !event.msg) return false;
  const msg = event.msg;
  if (msg.others === true) return false;
  if (msg.received || offerResult(msg) !== undefined) return false;
  if (typeof msg.promptId === "string" && msg.promptId.startsWith("optchat-")) return false;
  const provenance = msg._meta?.provenance;
  if (provenance !== undefined && provenance !== null) return false;
  const text = String(msg.text ?? "");
  const trimmedStart = text.trimStart();
  if (HARNESS_QUEUED.some((prefix) => trimmedStart.startsWith(prefix))) return false;
  if (options?.raw) {
    const hasAttachment =
      promptImages(msg.images).length > 0 || recordedPromptParts(msg)?.some((part) => part.kind !== "text") === true;
    if (!text.trim() && !hasAttachment) return false;
  }
  const incoming = incomingPrompt(text, msg, options?.context);
  return incoming === undefined || incoming.kind === "prompt";
}
