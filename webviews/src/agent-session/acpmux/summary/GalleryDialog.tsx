// The chat's gallery over the pane: a grid of every image and render the chat produced
// (chatGallery.ts), filtered by kind. An image opens the image viewer; a render is its card, run
// in place as in the transcript.
import { useMemo, useRef, useState } from "react";
import { Dialog } from "../../../ui/Dialog";
import { keyedIconProps } from "../../../ui/DialogButton";
import { RenderCard } from "../../../chat/transcript/conversation/RenderCard";
import { canRender } from "../../../chat/transcript/conversation/renderCardModel";
import { ToolImages } from "../../../chat/transcript/conversation/ToolRow";
import { ImageViewerContext } from "../../../chat/transcript/conversation/imageViewerContext";
import { Close } from "../../../chat/transcript/conversation/icons";
import { belowTabRowStyle, useTabRow } from "../../../chat/transcript/header/tabRow";
import { useT } from "../../../chat/transcript/i18n";
import type { AcpmuxRow } from "../../../chat/transcript/model";
import { chatGallery, galleryItems, type GalleryFilter } from "./chatGallery";

const FILTERS: readonly GalleryFilter[] = ["all", "image", "tool", "render"];
const FILTER_LABEL = {
  all: "gallery.all",
  image: "gallery.images",
  tool: "plus.tools",
  render: "gallery.renders",
} as const;

export function GalleryDialog({
  rows,
  onClose,
  onOpenImage,
}: {
  rows: readonly AcpmuxRow[];
  onClose(): void;
  onOpenImage?: (src: string, alt: string, path?: string) => void;
}) {
  const t = useT();
  const close = useRef<HTMLButtonElement>(null);
  const items = useMemo(() => chatGallery(rows), [rows]);
  const [filter, setFilter] = useState<GalleryFilter>("all");
  const shown = galleryItems(items, filter);
  const framed = canRender();
  // Below the pane's tab row, as the image viewer (header/tabRow.ts belowTabRowStyle).
  const below = belowTabRowStyle(useTabRow());
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      label={t("gallery.title")}
      className="acpmux-chat-gallery ui-glass"
      backdropClassName="acpmux-image-viewer-backdrop"
      style={below}
      initialFocus={close}
    >
      <div className="acpmux-image-viewer-bar">
        <span className="acpmux-image-viewer-title">{t("gallery.title")}</span>
        <span className="acpmux-chat-gallery-filters">
          {FILTERS.filter((kind) => kind !== "tool" || items.some((item) => item.kind === "tool")).map((kind) => (
            <button
              key={kind}
              type="button"
              className="acpmux-chat-gallery-filter"
              aria-pressed={filter === kind}
              onClick={() => setFilter(kind)}
            >
              {t(FILTER_LABEL[kind])}{" "}
              <span className="acpmux-chat-gallery-count">{galleryItems(items, kind).length}</span>
            </button>
          ))}
        </span>
        <button
          type="button"
          className="acpmux-image-viewer-action"
          ref={close}
          {...keyedIconProps(t("image.close"), "escape")}
          onClick={onClose}
        >
          <Close />
        </button>
      </div>
      <div className="acpmux-chat-gallery-grid">
        {shown.map((item) =>
          item.kind === "image" ? (
            <figure key={item.key} className="acpmux-chat-gallery-tile" data-gallery-kind="image">
              <button
                type="button"
                className="acpmux-chat-gallery-image"
                data-open-image={onOpenImage ? "" : undefined}
                draggable
                title={item.alt}
                disabled={!onOpenImage}
                onClick={() => onOpenImage?.(item.src, item.alt)}
              >
                <img src={item.src} alt={item.alt} />
              </button>
            </figure>
          ) : item.kind === "tool" ? (
            <figure key={item.key} className="acpmux-chat-gallery-tile" data-gallery-kind="tool">
              <ImageViewerContext.Provider value={onOpenImage}>
                <ToolImages sources={[item.source]} />
              </ImageViewerContext.Provider>
            </figure>
          ) : (
            <figure key={item.key} className="acpmux-chat-gallery-tile is-render" data-gallery-kind="render">
              {/* The pane on a dev server has no render frame (RenderCard.tsx): the title alone. */}
              {framed ? (
                <RenderCard call={item.call} />
              ) : (
                <span className="acpmux-chat-gallery-title">{item.call.title ?? t("render.untitled")}</span>
              )}
            </figure>
          ),
        )}
      </div>
    </Dialog>
  );
}
