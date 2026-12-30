// What `debug.agent_pane action=chat_state` reads of the queue (ComposerQueue.tsx): each queued row as
// the page draws it, so a capture slot that cannot see the window still checks a row's text and its
// thumbnails (QueuedImages.tsx keeps each one's id and state on its slot). Read-only.

export type QueuedThumbnail = "reading" | "missing" | "loading" | "loaded" | "failed";

export type QueuedRowState = {
  promptId: string;
  /// The row's text, or the edit field's while it is edited (its first 400 characters, as userBubbles).
  text: string;
  editing: boolean;
  /// `label` is the thumbnail's drawn label (imageLabel), not always the file's name.
  images: { id: string; label: string; thumbnail: QueuedThumbnail | "" }[];
};

const TEXT_NODE = 3;

/// Rows folded away are not drawn, so not listed.
export function queuedRowsState(root: ParentNode = document): QueuedRowState[] {
  const rowNodes = root.querySelectorAll<HTMLElement>(".acpmux-queued[data-prompt-id]");
  const out: QueuedRowState[] = [];
  for (let i = 0; i < rowNodes.length; i += 1) {
    const row = rowNodes[i]!;
    const field = row.querySelector<HTMLTextAreaElement>(".acpmux-queued-edit");
    let text: string;
    if (field) {
      text = field.value;
    } else {
      // The prompt's own words, without the Steering label drawn in front of them.
      const clamp = row.querySelector(".acpmux-queued-clamp");
      if (clamp) {
        let joined = "";
        const nodes = clamp.childNodes;
        for (let c = 0; c < nodes.length; c += 1) {
          const node = nodes[c]!;
          if (node.nodeType === TEXT_NODE && node.textContent) joined += node.textContent;
        }
        text = joined;
      } else {
        text =
          row.querySelector(".cv-user__bubble")?.textContent ??
          row.querySelector(".cv-annotation-chip__label")?.textContent ??
          "";
      }
    }
    const slotNodes = row.querySelectorAll<HTMLElement>(".acpmux-queued-image-slot");
    const images: QueuedRowState["images"] = [];
    for (let s = 0; s < slotNodes.length; s += 1) {
      const slot = slotNodes[s]!;
      images.push({
        id: slot.dataset.imageId ?? "",
        label: slot.querySelector(".acpmux-queued-image")?.getAttribute("title") ?? "",
        thumbnail: (slot.dataset.thumbnail ?? "") as QueuedThumbnail | "",
      });
    }
    out.push({
      promptId: row.dataset.promptId ?? "",
      text: text.slice(0, 400),
      editing: field !== null,
      images,
    });
  }
  return out;
}
