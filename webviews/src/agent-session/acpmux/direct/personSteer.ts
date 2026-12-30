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
  if (event.dir !== "mux" || event.kind !== "user_message" || event.msg?.steer !== true) return false;
  const msg = event.msg;
  if (msg.others === true) return false;
  if (msg.received || offerResult(msg) !== undefined) return false;
  if (typeof msg.promptId === "string" && msg.promptId.startsWith("optchat-")) return false;
  const provenance = msg._meta?.provenance;
  if (provenance !== undefined && provenance !== null) return false;
  const text = String(msg.text ?? "");
  const trimmedStart = text.trimStart();
  for (let i = 0; i < HARNESS_QUEUED.length; i += 1) {
    if (trimmedStart.startsWith(HARNESS_QUEUED[i]!)) return false;
  }
  if (options?.raw && !text.trim()) {
    let hasAttachment = promptImages(msg.images).length > 0;
    if (!hasAttachment) {
      const parts = recordedPromptParts(msg);
      if (parts) {
        for (let i = 0; i < parts.length; i += 1) {
          if (parts[i]!.kind !== "text") {
            hasAttachment = true;
            break;
          }
        }
      }
    }
    if (!hasAttachment) return false;
  }
  const incoming = incomingPrompt(text, msg, options?.context);
  return incoming === undefined || incoming.kind === "prompt";
}
