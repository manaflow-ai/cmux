import type { ComposerAttachment } from "./attachments";

/// What the composer holds around a Cloud start (Leo, 2026-11-09: "I can't click into the composer
/// at all to, like potentially type other stuff while it's doing that initial load situation"). The
/// start takes its prompt out of the composer (App.tsx `cloudStartHeld`), so while it runs the
/// composer holds only what was typed after it. That text goes to the host as the tab's unsent text
/// (`chat.unsentDraft`), and the host seeds the started chat's composer with it (CloudStartChat
/// `openUploaded`): nothing here, and nothing in the page's own storage, carries it.
export type CloudStartDraft = { text: string; attachments: ComposerAttachment[] };

function hasNonWhitespace(text: string): boolean {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 32 || (c >= 9 && c <= 13)) continue;
    if (c >= 128) return text.trim().length > 0;
    return true;
  }
  return false;
}

/// Whether a draft holds anything the person would miss.
export function holdsDraft(draft: CloudStartDraft | undefined): draft is CloudStartDraft {
  return Boolean(draft && (draft.attachments.length > 0 || hasNonWhitespace(draft.text)));
}

/// A failed start's prompt went back in front of what was typed meanwhile (ComposerHandle.restore,
/// with `typed` recorded then): the prompt alone, for a Retry, Run on This Mac or sign-in that sends
/// it, when the composer still holds exactly that pair. Undefined once the person changed it: then
/// what shows is what goes.
export function promptBeforeTyped(
  composer: CloudStartDraft,
  typed: CloudStartDraft,
): { prompt: CloudStartDraft; typed: CloudStartDraft } | undefined {
  const typedAtts = typed.attachments;
  const typedHasText = hasNonWhitespace(typed.text);
  if (!typedHasText && typedAtts.length === 0) return undefined;
  let promptText = composer.text;
  if (typedHasText) {
    const typedText = typed.text;
    const tailLen = typedText.length + 2;
    if (
      promptText.length < tailLen ||
      promptText.charCodeAt(promptText.length - tailLen) !== 10 ||
      promptText.charCodeAt(promptText.length - tailLen + 1) !== 10 ||
      !promptText.endsWith(typedText)
    ) {
      return undefined;
    }
    promptText = promptText.slice(0, -tailLen);
  }
  const composerAtts = composer.attachments;
  if (typedAtts.length === 0) {
    return {
      prompt: {
        text: promptText,
        attachments: composerAtts.slice(),
      },
      typed,
    };
  }
  if (composerAtts.length === 0) return undefined;
  if (typedAtts.length === 1) {
    const targetId = typedAtts[0]!.id;
    let found = false;
    const kept: ComposerAttachment[] = [];
    for (let i = 0; i < composerAtts.length; i += 1) {
      const chip = composerAtts[i]!;
      if (chip.id === targetId) found = true;
      else kept.push(chip);
    }
    if (!found) return undefined;
    return {
      prompt: { text: promptText, attachments: kept },
      typed,
    };
  }
  const ids = new Set<string>();
  for (let i = 0; i < typedAtts.length; i += 1) ids.add(typedAtts[i]!.id);
  if (composerAtts.length < ids.size) return undefined;
  let matched = 0;
  let seen: Set<string> | undefined;
  const kept: ComposerAttachment[] = [];
  for (let i = 0; i < composerAtts.length; i += 1) {
    const chip = composerAtts[i]!;
    if (ids.has(chip.id)) {
      if (!seen) seen = new Set<string>();
      if (!seen.has(chip.id)) {
        seen.add(chip.id);
        matched += 1;
      }
    } else {
      kept.push(chip);
    }
  }
  if (matched !== ids.size) return undefined;
  return {
    prompt: { text: promptText, attachments: kept },
    typed,
  };
}
