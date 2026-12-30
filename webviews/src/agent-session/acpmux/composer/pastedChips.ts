// The composer's side of a huge paste (pastedText.ts): it becomes a chip, unless Paste as Plain
// Text just ran (⇧⌘V, ⌥⇧⌘V or the prompt's menu: plainPaste.ts), and a chip's click puts its text back in the prompt.
import { type RefObject, useEffect, useRef } from "react";
import type { ComposerAttachment } from "../attachments";
import type { MarkdownFieldHandle } from "../MarkdownField";
import type { MadeFile } from "./attachmentIntakeModel";
import { isLargePaste, PASTE_FILE_CHARS, PASTED_TEXT_NAME, pastedTextAttachment, pastedTextFile } from "../pastedText";
import { remember } from "./pasteMarks";
import { isHugePrompt } from "../conversation/promptCollapse";
import { installPlainPaste, plainPasteRunning } from "./plainPaste";

function pasteRawText(expanding: { current: boolean }, field: MarkdownFieldHandle | null, text: string) {
  expanding.current = true;
  try {
    field?.pasteText(text);
  } finally {
    expanding.current = false;
  }
}

function removeAttachmentById(current: ComposerAttachment[], id: string): ComposerAttachment[] {
  let at = -1;
  for (let i = 0; i < current.length; i += 1) {
    if (current[i]!.id === id) {
      at = i;
      break;
    }
  }
  if (at < 0) return current;
  const next: ComposerAttachment[] = [];
  for (let i = 0; i < current.length; i += 1) {
    if (current[i]!.id !== id) next.push(current[i]!);
  }
  return next;
}

function findAttachmentById(current: readonly ComposerAttachment[], id: string): ComposerAttachment | undefined {
  for (let i = 0; i < current.length; i += 1) {
    const held = current[i]!;
    if (held.id === id) return held;
  }
  return undefined;
}

function removeAttachmentFromRef(attachments: RefObject<ComposerAttachment[]>, id: string) {
  attachments.current = removeAttachmentById(attachments.current, id);
}

function appendAttachmentToRef(attachments: RefObject<ComposerAttachment[]>, chip: ComposerAttachment) {
  attachments.current = [...attachments.current, chip];
}

export function usePastedChips(
  attachments: RefObject<ComposerAttachment[]>,
  setAttachments: (update: (current: ComposerAttachment[]) => ComposerAttachment[]) => void,
  field: RefObject<MarkdownFieldHandle | null>,
  /// Attaches a file the way a pasted file is (attachmentIntake.tsx): a paste past PASTE_FILE_CHARS
  /// goes as one. Unset, such a paste is a chip like any large one. `inText` false: the chip had no node
  /// (it is not at a caret), so the file goes at the start of the prompt (inlineAttachments.tsx `place`).
  attachFile?: (file: MadeFile, inText?: boolean) => void,
  /// While this says so (a chat's Cloud start, whose host carries the started chat's text, not its
  /// chips) a large paste stays text up to HUGE_PROMPT_CHARS, and a longer one is refused (`refuse`
  /// says why) instead of becoming a chip or a file.
  keepsText?: () => boolean,
  refuse?: () => void,
) {
  /// Set while a chip's text goes back into the prompt: that paste is never a chip.
  const expanding = useRef(false);
  /// How a held block pasted again opens its chip: the composer's own open (ComposerBox's inline
  /// hook), which keeps the chip for an undo first, as a click on the chip does. Unset, `expand`.
  const opens = useRef<((id: string) => void) | undefined>(undefined);
  /// The pastes that went into the draft as text (a chip's text put back too): the prompt sends
  /// each one still in it as pasted (pasteMarks.ts).
  const pastes = useRef<string[]>([]);
  // Paste and Match Style (⇧⌘V, ⌥⇧⌘V or the prompt's menu) is known page-wide (plainPaste.ts).
  useEffect(() => installPlainPaste(document), []);
  /// Whether this paste goes in raw: a chip's text going back, or Paste and Match Style's paste.
  const raw = () => expanding.current || plainPasteRunning(document);
  /// Puts chip `id`'s text back in the prompt, as a paste of it, and drops the chip: at the chip's
  /// place in the text, or at the caret when it has none.
  const expand = (id: string) => {
    const chip = findAttachmentById(attachments.current, id);
    if (chip?.kind !== "pasted" || chip.text === undefined) return;
    // Ahead of the render, so a paste of the same block at once makes it a chip again.
    removeAttachmentFromRef(attachments, id);
    setAttachments((current) => removeAttachmentById(current, id));
    field.current?.focus();
    // Its place in the text goes, and the caret with it, so its text goes in where the chip was
    // (composer/inlineAttachments.tsx), wherever the caret was before.
    field.current?.removeInline(id, true);
    pasteRawText(expanding, field.current, chip.text);
  };
  /// Sends chip `id`'s text as a file instead (Leo, 2026-11-07: "it just becomes this, like, .txt,
  /// kind of like an attachment"): the chip and its place in the prompt go, a Pasted text.txt comes.
  const keepAsFile = (id: string) => {
    const chip = findAttachmentById(attachments.current, id);
    if (!attachFile || chip?.kind !== "pasted" || chip.text === undefined) return;
    // A chip with no node in the text (a value from outside took it away) gets its node back first,
    // at the start of the prompt where every such attachment goes, as no undo step of its own: the
    // file then takes that node's place, and an undo brings the paste back into it. Without a node,
    // an undo would take the file out with nothing to bring back (router review of #39955, F1).
    const inText =
      (field.current?.inlineIds()?.includes(id) ?? true) ||
      (field.current?.insertInline([id], false, "restore") ?? false);
    removeAttachmentFromRef(attachments, id);
    setAttachments((current) => removeAttachmentById(current, id));
    // The caret goes to where the chip was, so the file is placed there, wherever the caret was.
    field.current?.removeInline(id, true);
    attachFile({ name: PASTED_TEXT_NAME, type: "text/plain", file: pastedTextFile(chip.text) }, inText);
  };
  return {
    expanding,
    opens,
    pastes,
    /// Makes pasted `text` a chip when it is huge; true when it did. The same block pasted again
    /// while its chip is held does what a click on that chip does (`expand`): its text goes into the
    /// prompt and the chip goes, never a second chip (Leo, 2026-10-28: "double paste of long block
    /// text should reveal it instead of duplicating the paste", "if you paste that and then paste
    /// again, then you don't have to click it. It just does it.").
    take(text: string): boolean {
      if (keepsText?.()) {
        if (!isHugePrompt(text)) {
          pastes.current = remember(pastes.current, text);
          return false;
        }
        refuse?.();
        return true;
      }
      // Past what a prompt carries it is a file, Paste as Plain Text or not.
      if (attachFile && text.length > PASTE_FILE_CHARS) {
        // Its tile shows now; its bytes are made a slice per task after (copying 100 MB of text in
        // the paste's own task held the page for 160 ms before the tile showed).
        attachFile({ name: PASTED_TEXT_NAME, type: "text/plain", file: pastedTextFile(text) });
        return true;
      }
      if (raw() || !isLargePaste(text)) {
        pastes.current = remember(pastes.current, text);
        return false;
      }
      let same: ComposerAttachment | undefined;
      const heldList = attachments.current;
      for (let i = 0; i < heldList.length; i += 1) {
        const held = heldList[i]!;
        if (held.kind === "pasted" && held.text === text) {
          same = held;
          break;
        }
      }
      if (same) {
        (opens.current ?? expand)(same.id);
        return true;
      }
      const chip = pastedTextAttachment(text);
      // Ahead of the render, so a second paste at once counts this one.
      appendAttachmentToRef(attachments, chip);
      setAttachments((current) => [...current, chip]);
      return true;
    },
    expand,
    /// Unset when the composer cannot attach a file.
    keepAsFile: attachFile ? keepAsFile : undefined,
  };
}
