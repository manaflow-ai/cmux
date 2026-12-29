// A file still attaching never holds the person's Send (Leo, 2026-11-17: "I drag and drop it in
// are you encoding", "Just make it look like it's sent or just send it"). A dropped, pasted
// or picked file that is not yet a chip (its path still being asked of the host, or its bytes still
// streaming to the chat's machine) goes with the prompt as a stand-in chip: the prompt leaves the
// composer and shows as sent at once, and the chat's client hands it to the agent once every
// stand-in became its chip (direct.ts `send`). A prompt still never goes without the file it was
// sent with (Leo, 2026-11-01: "oh i guess mp4 couldnt get sent"): a file that fails fails the
// prompt's row, with the host's words.
import type { ComposerAttachment } from "../attachments";
import { translate } from "../i18n";

/// What a stand-in became: its chip (the link to the file, under the stand-in's id), or why not.
export type BehindSendResult = { chip: ComposerAttachment } | { error: string };

/// Each stand-in still on its way, by chip id. The page's own: a stand-in leaves no copy of a file.
const waiting = new Map<string, Promise<BehindSendResult>>();

/// Registers stand-in `id`, which `result` settles: what the composer's intake makes of its file.
export function sendBehind(id: string, result: Promise<BehindSendResult>): void {
  waiting.set(id, result);
}

/// A pending or failed file must pass through attachment settlement before it can go.
export function isBehindSend(
  chip: Pick<ComposerAttachment, "id"> & Partial<Pick<ComposerAttachment, "attachmentError" | "kind" | "path">>,
): boolean {
  return chip.attachmentError !== undefined || waiting.has(chip.id) || (chip.kind === "link" && !chip.path);
}

/// What stand-in `id` became, once it did; taken once. A chip that is no stand-in is itself.
export async function settleBehindSend(chip: ComposerAttachment): Promise<BehindSendResult> {
  if (chip.attachmentError !== undefined) return { error: chip.attachmentError };
  const result = waiting.get(chip.id);
  if (!result) {
    // A restored draft may have only the stand-in's name. It still needs a real path.
    if (chip.kind === "link" && !chip.path) return { error: translate("upload.notCompleted") };
    return { chip };
  }
  try {
    const settled = await result;
    // Its place in the prompt's text stays the stand-in's.
    return "chip" in settled
      ? { chip: chip.inline ? { ...settled.chip, inline: true } : { ...settled.chip } }
      : settled;
  } finally {
    waiting.delete(chip.id);
  }
}

/// `attachments` with each stand-in settled: the chips, and the first failure's words, if any.
export async function settleAllBehindSend(
  attachments: readonly ComposerAttachment[],
): Promise<{ attachments: ComposerAttachment[]; error?: string }> {
  const results = await Promise.all(attachments.map(settleBehindSend));
  const chips: ComposerAttachment[] = [];
  let error: string | undefined;
  for (let i = 0; i < results.length; i += 1) {
    const result = results[i]!;
    if ("chip" in result) chips.push(result.chip);
    else if (error === undefined) error = result.error;
  }
  return error !== undefined ? { attachments: chips, error } : { attachments: chips };
}
