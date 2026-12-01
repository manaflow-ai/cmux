import type { ComposerAttachment } from "../../chat/transcript/attachments";
import { translate } from "../../chat/transcript/i18n";

/// A selected transcript span becomes one named context chip. Each invocation keeps its own id so
/// repeated selections remain available instead of replacing the previous chapter context.
export function transcriptSelectionAttachment(text: string): ComposerAttachment | undefined {
  const value = text.trim();
  if (!value) return undefined;
  return {
    id: `transcript-selection-${crypto.randomUUID()}`,
    kind: "text",
    name: translate("composer.selection"),
    mimeType: "text/plain",
    size: value.length,
    text: value,
  };
}
