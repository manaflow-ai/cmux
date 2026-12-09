// Reroutes GUI agent chat prompts (and all attached images/files) to a new `agy` terminal tab
// via the native `chat.rerouteToTerminal` bridge op when `agentPane.reroutePromptsToAgyTerminal`
// is enabled.
import { unescapeTextMarks, withoutInlineTokens, type ComposerAttachment } from "./attachments";
import { liftInlineImages } from "./inlineImages";

/// What New Tab's `onAsk` answers when the prompt went to an agy terminal tab, so the page clears its draft only
/// then (a launch row or a chat that started normally keeps it).
export const reroutedToAgyTerminal = Object.freeze({ reroutedToAgyTerminal: true as const });

export type AgyTerminalRerouteAttachment = {
  name: string;
  mimeType: string;
  path?: string;
  data?: string;
  text?: string;
};

export type AgyTerminalReroutePayload = {
  text: string;
  cwd?: string;
  harness?: string;
  attachments: AgyTerminalRerouteAttachment[];
};

export function buildAgyTerminalReroutePayload(
  rawText: string,
  rawAttachments: readonly ComposerAttachment[] = [],
  context: { cwd?: string; harness?: string } = {},
): AgyTerminalReroutePayload | undefined {
  const lifted = liftInlineImages(rawText, [...rawAttachments]);
  const known = new Set(lifted.attachments.map((attachment) => attachment.id));
  const text = unescapeTextMarks(withoutInlineTokens(lifted.text, (id) => known.has(id))).trim();
  const attachments: AgyTerminalRerouteAttachment[] = [];

  for (const attachment of lifted.attachments) {
    if (attachment.kind === "image") {
      const path = attachment.originalPath || attachment.path;
      const data = attachment.data;
      if (!path && !data) continue;
      attachments.push({
        name: attachment.originalName || attachment.name || "image.png",
        mimeType: attachment.mimeType || "image/png",
        ...(path ? { path } : {}),
        ...(data ? { data } : {}),
      });
      continue;
    }
    if (attachment.kind === "link") {
      if (!attachment.path) continue;
      attachments.push({
        name: attachment.name || "file",
        mimeType: attachment.mimeType || "",
        path: attachment.path,
      });
      continue;
    }
    if (attachment.kind === "document" || attachment.kind === "audio") {
      const path = attachment.path;
      const data = attachment.data;
      if (!path && !data) continue;
      attachments.push({
        name: attachment.name || (attachment.kind === "document" ? "document.pdf" : "audio"),
        mimeType: attachment.mimeType || (attachment.kind === "document" ? "application/pdf" : ""),
        ...(path ? { path } : {}),
        ...(data ? { data } : {}),
      });
      continue;
    }
    if (attachment.kind === "text" || attachment.kind === "pasted") {
      if (attachment.path || attachment.text) {
        attachments.push({
          name: attachment.name || (attachment.kind === "pasted" ? "pasted.txt" : "file.txt"),
          mimeType: attachment.mimeType || "text/plain",
          ...(attachment.path ? { path: attachment.path } : {}),
          ...(attachment.text ? { text: attachment.text } : {}),
        });
      }
      if (attachment.kind === "text" && attachment.shot?.data) {
        attachments.push({
          name: `${attachment.name || "selection"}.png`,
          mimeType: attachment.shot.mimeType || "image/png",
          data: attachment.shot.data,
        });
      }
    }
  }

  if (!text && attachments.length === 0) return undefined;
  return {
    text,
    ...(context.cwd ? { cwd: context.cwd } : {}),
    ...(context.harness ? { harness: context.harness } : {}),
    attachments,
  };
}
