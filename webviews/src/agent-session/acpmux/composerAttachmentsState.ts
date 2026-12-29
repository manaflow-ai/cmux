// What `debug.agent_pane action=chat_state` reads of the composer's attachment tiles
// (composer/attachmentIntake.tsx, and the ones placed in the prompt, composer/inlineAttachments.tsx),
// so a capture that only sees frames can tell a tile still uploading from one that failed and why
// (Leo, 2026-10-31: "idk what's going on with video attachments"). Read-only.

export type ComposerAttachmentState = {
  /// The tile's accessible name: the file's name (an image's says it is one).
  name: string;
  /// `loading`: still read or uploaded (a send waits for it); `failed`: could not be attached;
  /// `staged`: goes with the next send.
  state: "loading" | "failed" | "staged";
  /// A failed tile's reason (its tooltip), or a still-trying one's (its words and the host's).
  reason?: string;
  /// A loading tile whose upload failed and has been asked again on its own for the house deadline
  /// (composer/uploadRetry.ts): it says "Still trying to upload…".
  stillTrying?: boolean;
  /// How much of a loading tile's upload reached the host, 0 to 100, once one streams.
  percent?: number;
};

// A staged chip placed in the prompt is its strip tile inside an inline wrapper: the tile is read.
const TILES = '.acpmux-attachment, .acpmux-md-inline-chip:not([data-chip="strip"])';

export function composerAttachmentsState(root: ParentNode = document): ComposerAttachmentState[] {
  const tiles = root.querySelectorAll<HTMLElement>(TILES);
  const out: ComposerAttachmentState[] = [];
  for (let i = 0; i < tiles.length; i += 1) {
    const tile = tiles[i]!;
    const failed = tile.classList.contains("acpmux-attachment-failed") || tile.dataset.state === "failed";
    const loading = !failed && tile.getAttribute("aria-busy") === "true";
    const state = failed ? "failed" : loading ? "loading" : "staged";
    const progress = loading ? tile.querySelector<HTMLProgressElement>("progress") : null;
    const stillTrying = loading && tile.hasAttribute("data-still-trying");
    const entry: ComposerAttachmentState = {
      name: tile.getAttribute("aria-label") ?? tile.getAttribute("title") ?? "",
      state,
    };
    if (failed) entry.reason = tile.getAttribute("title") ?? "";
    if (stillTrying) {
      entry.reason = tile.getAttribute("title") ?? "";
      entry.stillTrying = true;
    }
    if (progress) entry.percent = Number(progress.value);
    out.push(entry);
  }
  return out;
}
