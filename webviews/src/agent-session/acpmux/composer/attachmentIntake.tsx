// The prompt's attachments, one implementation for every composer (Leo 2026-10-19: "i cant paste in
// pictures in the new tab area but it works in the existing chats"): a chat's composer (Composer.tsx)
// and the New Tab page's field (newtab/NewTabScreen.tsx) take a pasted or dropped image or file the
// same way, show it as the same chip, and send it with the prompt.
import React, { useCallback, useContext, useEffect, useId, useLayoutEffect, useRef, useState } from "react";

import { ContextMenu } from "../../../ui/ContextMenu";
import { Dialog } from "../../../ui/Dialog";
import { inlineCopyParent, thumbnail, type ComposerAttachment } from "../attachments";

import { ImageViewerContext } from "../conversation/imageViewerContext";
import {
  decodeImage,
  keepSentImage,
  knownImageSize,
  loadSentImage,
  markDrawn,
  rememberImageSize,
  sentImageEntry,
} from "../conversation/imageEntries";
import { readLinkedImage } from "../chips/host";
import { linkedImagePath } from "../conversation/userBubbleModel";
import { Close, FileDoc, ImageIcon, PlayTriangle, Spinner } from "../conversation/icons";
import { usePaneLanguage, useT } from "../i18n";
import { imageLabel } from "../imageLabel";
import { pasteLines, pasteName } from "../conversation/promptCollapse";
import { keptThumb, localImagePreview } from "./imagePool";
import { localDraftShape, useDraftRatio } from "./draftMediaShape";
import { thumbRatio, type Thumb } from "./imageWork";
import { useStripReorder } from "./stripReorder";
import { copiesAsImage, copyAttachmentImage, dragAttachmentImage, isCopyKey } from "./attachmentImageCopy";

import { SourceBadge } from "./SourceBadge";
import { useSourceLabel, withSourceLabel } from "./sourceBadgeModel";
import { FADE_BAND_PX } from "../markdownFieldModel";
import { useScrollEdges } from "../summary/scrollEdges";
import { isVideoAttachment } from "./videoAttachments";
import { chipVideoRatio, videoShapeStyle } from "./videoShape";
import { VideoAttachmentTile } from "./VideoAttachmentTile";
import { useAttachedVideoPlayer } from "./videoAttachmentTileModel";
import { FileAttachment } from "../FileAttachment";
import { PastedTextChip } from "./PastedTextChip";
import { UIPickChip } from "./UIPickChip";
import { BrowserPickChip } from "./BrowserPickChip";
import { isBrowserPick } from "./browserPickModel";
import { isUIPick } from "./uiPickModel";
import { TextAttachmentCard } from "./TextAttachmentCard";
import { pastedSize } from "./textAttachmentCardModel";
import { ATTACHMENT_LABELS, imageShape, type PendingAttachment } from "./attachmentIntakeModel";
import { RemoveGlyph } from "./RemoveGlyph";
import { revealControls } from "../../../ui/revealCover";
import "../../../ui/motion/motion.css";
import { AttachmentPreviewBoundary } from "./AttachmentPreviewBoundary";
import { chipRef } from "../conversation/sendMorph";
import { PasteLoadingMark } from "./pasteLoading";
import { PASTE_LOADING_CLASS, usePasteLoadingLook } from "./pasteLoadingLook";
import { intl } from "../../../ui/intl";
import { useLasting } from "../../../ui/lasting";

/// The staged attachments' chips over the prompt, with a refusal's note.
export function AttachmentStrip({
  attachments,
  pending = [],
  error,
  codex = false,
  onRemove,
  onExpand,
  onKeepFile,
  onCancel,
  onReorder,
  originalFailures,
  selected = false,
  trailing,
}: {
  attachments: readonly ComposerAttachment[];
  /// Chips after the attachments that are not attachments (the draft's annotations chip:
  /// annotations/AnnotationChip.tsx); the strip shows for them alone too.
  trailing?: React.ReactNode;
  /// The prompt's whole draft is selected (Select All): the chips are in it, and show so.
  selected?: boolean;
  /// Why a staged image's original failed to upload, by chip id (useAttachmentIntake): it is saved
  /// again on its own while its preview still sends, and its chip says so once that lasts.
  originalFailures?: Readonly<Record<string, string>>;
  /// A staged chip dragged (or moved with Option-Left/Right) to `index`; unset, chips stay put.
  onReorder?(id: string, index: number): void;
  /// Files still being read: a placeholder chip each, after the staged ones (PendingAttachment).
  pending?: readonly PendingAttachment[];
  /// A pending chip's ×; unset, the chip has none.
  onCancel?(id: string): void;
  error?: string;
  codex?: boolean;
  onRemove(id: string): void;
  /// A pasted text chip's click: its text goes back into the prompt (pastedText.ts). Unset, the chip
  /// only shows.
  onExpand?(id: string): void;
  /// A pasted text chip's Keep as .txt: it goes as a file instead. Unset, the chip has no such button.
  onKeepFile?(id: string): void;
}) {
  const t = useT();
  // More chips than fit scroll sideways: the side with chips past it is marked, and the CSS fades it
  // by the prompt's band (composerAttachments.css).
  const edges = useScrollEdges("x");
  /// What a move says to assistive technology: the chip and where it is now.
  const [announced, setAnnounced] = useState("");
  // The chips and the pane's language as they are now: the move below is made once.
  const live = useRef({ attachments, t });
  live.current = { attachments, t };
  const [move] = useState(() => (id: string, index: number) => {
    const { attachments: chips, t: translate } = live.current;
    const chip = chips.find((attachment) => attachment.id === id);
    reorderTo.current?.(id, index);
    if (chip)
      setAnnounced(
        translate(ATTACHMENT_LABELS.moved, {
          name: chip.name,
          position: index + 1,
          count: chips.length,
        }),
      );
  });
  const reorderTo = useRef(onReorder);
  reorderTo.current = onReorder;
  // A picture dragged out of the strip goes to the host, which drags its file to another app
  // (attachmentImageCopy.ts); any other chip stays the strip's to reorder.
  const [dragOut] = useState(() => (id: string) => {
    const { attachments: chips, t: translate } = live.current;
    const chip = chips.find((attachment) => attachment.id === id);
    if (!chip || !copiesAsImage(chip)) return false;
    void dragAttachmentImage(chip, imageLabel(translate, { name: chip.name })).catch(() => {});
    return true;
  });
  const reorder = useStripReorder(
    attachments.map((attachment) => attachment.id),
    onReorder ? move : undefined,
    dragOut,
  );
  const hint = useId();
  const reorderRef = reorder.ref;
  // Cmd-C on a focused picture chip (any of its buttons) copies it, as its menu's Copy does.
  const [stripNode, setStripNode] = useState<HTMLElement | null>(null);
  useEffect(() => {
    if (!stripNode) return;
    const key = (event: KeyboardEvent) => {
      if (!isCopyKey(event) || !(event.target instanceof Element)) return;
      const slot = event.target.closest<HTMLElement>(".acpmux-attachment-slot");
      const chip = live.current.attachments[Number(slot?.dataset.attachmentIndex ?? -1)];
      if (!chip || !copiesAsImage(chip)) return;
      event.preventDefault();
      event.stopPropagation();
      void copyAttachmentImage(chip, imageLabel(live.current.t, { name: chip.name })).catch(() => {});
    };
    stripNode.addEventListener("keydown", key);
    return () => stripNode.removeEventListener("keydown", key);
  }, [stripNode]);
  const stripRef = useCallback(
    (node: HTMLElement | null) => {
      edges(node);
      reorderRef(node);
      setStripNode(node);
    },
    [edges, reorderRef],
  );
  // The drop overlay says what a drag does (composer/DropOverlay.tsx); a note here would grow the
  // composer mid-drag.
  if (attachments.length === 0 && pending.length === 0 && !error && !trailing) return null;
  return (
    <fieldset
      ref={stripRef}
      className="acpmux-attachments"
      data-selected={selected ? "" : undefined}
      data-reorder={onReorder && attachments.length > 1 ? "" : undefined}
      aria-describedby={onReorder && attachments.length > 1 ? hint : undefined}
      aria-label={t(ATTACHMENT_LABELS.attachments)}
      style={{ "--acpmux-md-fade-band": `${FADE_BAND_PX}px` } as React.CSSProperties}
    >
      {attachments.map((attachment, index) => (
        // A slot that draws nothing of its own (display: contents): it names the chip for a drag.
        <div
          key={attachment.id}
          className="acpmux-attachment-slot"
          data-attachment-index={index}
          // Where its chip is when the prompt goes: sent from the latest row, it moves from there
          // to its slot in the message (conversation/sendMorph.ts).
          ref={chipRef(attachment.id)}
          data-dragging={reorder.dragging === attachment.id || undefined}
        >
          <AttachmentChip
            attachment={attachment}
            codex={codex}
            onRemove={onRemove}
            {...(onExpand ? { onExpand } : {})}
            {...(onKeepFile ? { onKeepFile } : {})}
            {...(originalFailures?.[attachment.id] ? { originalFailed: originalFailures[attachment.id] } : {})}
          />
        </div>
      ))}
      {pending.map((chip) => (
        <PendingChip key={chip.id} chip={chip} {...(onCancel ? { onCancel } : {})} />
      ))}
      {trailing}
      {error && <output className="acpmux-attachment-note">{error}</output>}
      {onReorder && attachments.length > 1 && (
        <span id={hint} className="visually-hidden acpmux-attachment-voiceover-only">
          {t(ATTACHMENT_LABELS.reorderHint)}
        </span>
      )}
      <output className="visually-hidden acpmux-attachment-voiceover-only" aria-live="polite">
        {announced}
      </output>
    </fieldset>
  );
}

/// A file still being read: an image's tile in the shape of an image chip, or a file's chip with its
/// name, with a spinner and a × that cancels it. One that could not be attached says why, with only
/// its ×. One whose upload failed keeps loading while it is asked again on its own, and says "Still
/// trying to upload…" (with the host's words) once that lasts, never with a Retry.
export function PendingChip({ chip, onCancel }: { chip: PendingAttachment; onCancel?(id: string): void }) {
  const t = useT();
  const look = usePasteLoadingLook();
  const ratio = useDraftRatio(chip[localDraftShape]);
  const name = chip.image ? imageLabel(t, { name: chip.name }) : chip.name;
  const still = useStillUploading(chip, name);
  if (ratio === 0) return null;
  const remove = onCancel && (
    <button
      type="button"
      className="acpmux-attachment-remove"
      ref={revealControls}
      aria-label={t(chip.failed ? ATTACHMENT_LABELS.removeAttachment : ATTACHMENT_LABELS.cancelAttachment, { name })}
      onClick={() => onCancel(chip.id)}
    >
      <RemoveGlyph />
    </button>
  );
  // A video wears the glass from its drop on, resolving its path too: the tile it becomes keeps that
  // look until its poster comes (VideoAttachmentTile.tsx), so a video loads in one look.
  const pendingClass =
    chip.resolvingPath && !chip.video
      ? "acpmux-attachment-pending"
      : `acpmux-attachment-pending ${PASTE_LOADING_CLASS}`;
  const indicator = !chip.resolvingPath && (
    <PasteLoadingMark
      look={look}
      size={16}
      className="acpmux-attachment-spinner"
      upload={chip.progress === undefined ? undefined : <UploadProgress value={chip.progress} name={name} />}
    />
  );
  if (!chip.image && !chip.video) {
    // Keep the same file body, byte count and icon slot while the path is resolved or uploaded.
    const { failed } = chip;
    return (
      <div
        className={`acpmux-attachment acpmux-attachment-file ${failed ? "acpmux-attachment-failed" : pendingClass}`}
        aria-label={name}
        aria-busy={failed ? undefined : "true"}
        data-paste-look={failed || chip.resolvingPath ? undefined : look}
        {...(still ? { "data-still-trying": "" } : {})}
        /* tooltip-allow: the tile shows no reason; the tooltip says why it failed or is still trying */
        title={chip.failed ?? still}
      >
        <FileAttachment
          file={{ name, size: chip.fileSize }}
          remove={remove}
          {...(failed ? { failure: failed } : still ? { failure: still } : {})}
          {...(failed ? {} : { statusIcon: indicator })}
        />
      </div>
    );
  }
  // A video, like an image, loads in the tile its poster will fill.
  const shape = chip.image
    ? imageShape(ratio ? { width: ratio, height: 1 } : chip.size)
    : videoShapeStyle(ratio ?? chip.videoShape);
  const style =
    shape || chip.preview
      ? { ...shape, ...(chip.preview ? { backgroundImage: `url("${chip.preview}")` } : {}) }
      : undefined;
  // One that could not be attached keeps its shape: what it is (its kind's glyph, a file's name)
  // and its ×; why is in its tooltip (Leo, 2026-10-31: "video attachments (big attachments?) still
  // sucks", over a strip of empty tiles with only an underlined Retry).
  if (chip.failed)
    return (
      <div
        className="acpmux-attachment acpmux-attachment-image acpmux-attachment-failed"
        aria-label={name}
        {...(chip.video ? { "data-video-shape": "", style: videoShapeStyle(ratio ?? chip.videoShape) } : {})}
        /* tooltip-allow: the tile shows no reason; the tooltip says why it failed */ title={chip.failed}
      >
        {chip.image ? (
          <ImageIcon size={16} className="acpmux-attachment-failed-icon" />
        ) : (
          <PlayTriangle size={16} className="acpmux-attachment-failed-icon" />
        )}
        {remove}
      </div>
    );
  return (
    <div
      className={`acpmux-attachment acpmux-attachment-image ${pendingClass}`}
      data-paste-look={chip.resolvingPath && !chip.video ? undefined : look}
      aria-busy="true"
      aria-label={name}
      // tooltip-allow: the tile is a picture; once its upload has been asked again a while, the
      // tooltip says it is still trying and why.
      {...(still ? { "data-still-trying": "", title: still } : {})}
      // The image's shape from its header (the slot its thumbnail ends in), and its own picture
      // behind the spinner (a background, not an <img>: the strip's images are its ready chips).
      {...(chip.image && shape ? { "data-sized": "" } : {})}
      {...(chip.video ? { "data-video-shape": "" } : {})}
      {...(chip.sizing ? { "data-sizing": "" } : {})}
      {...(chip.preview ? { "data-instant": "" } : {})}
      {...(style ? { style } : {})}
    >
      {chip.video ? (
        <>
          {/* The tile's own play glyph, where the ready tile draws it. */}
          <span className="ui-glass acpmux-attachment-video-play" data-video-glyph="" aria-hidden="true">
            <PlayTriangle size={12} style={{ color: "inherit" }} />
          </span>
          {/* An upload's progress only: the glyph is its loading mark, as on the tile it becomes. */}
          {chip.progress !== undefined && indicator}
        </>
      ) : chip.resolvingPath ? (
        <ImageIcon size={16} />
      ) : (
        indicator
      )}
      {remove}
    </div>
  );
}

/// A loading image tile's picture, from the file itself (PendingAttachment `preview`): under the
/// tile's spinner, filling it, until the chip it becomes takes its place. One the engine cannot
/// draw (a HEIC in Chromium) just goes, leaving the tile as it was.
export function InstantPreview({ src }: { src: string }) {
  const [broken, setBroken] = useState(false);
  if (broken) return null;
  return (
    <img className="acpmux-attachment-instant" src={src} alt="" draggable={false} onError={() => setBroken(true)} />
  );
}

/// A loading chip whose upload failed and is asked again on its own (PendingAttachment `retrying`),
/// once that has lasted the house deadline (lasting.ts; the gallery's zero grace shows it at once):
/// its one quiet line, "Still trying to upload {name}…" over the host's words, for its tooltip.
/// Undefined before, and for any other chip.
export function useStillUploading(
  chip: Pick<PendingAttachment, "retrying" | "failed">,
  name: string,
): string | undefined {
  const t = useT();
  const lasting = useLasting(Boolean(chip.retrying) && !chip.failed);
  if (!lasting || !chip.retrying) return undefined;
  return `${t(ATTACHMENT_LABELS.stillUploading, { name })}\n${chip.retrying}`;
}

/// How much of a file streaming to the chat's machine is there: a ring that fills, on its tile. The
/// `<progress>` is for assistive technology only, hidden by the strip's own class: the agent pane
/// does not load the pages' global `.visually-hidden`, so with it the native bar drew beside the
/// ring, a lone progress bar at the composer's top left (Leo, 2026-11-06, a picture sent under load).
export function UploadProgress({ value, name, size = 16 }: { value: number; name: string; size?: number }) {
  const percent = Math.round(value * 100);
  const radius = 6;
  const circumference = 2 * Math.PI * radius;
  return (
    <>
      <progress className="acpmux-attachment-voiceover-only" aria-label={name} max={100} value={percent} />
      <svg className="acpmux-attachment-progress" width={size} height={size} viewBox="0 0 16 16" aria-hidden="true">
        <circle className="acpmux-attachment-progress-track" cx="8" cy="8" r={radius} />
        <circle
          className="acpmux-attachment-progress-arc"
          cx="8"
          cy="8"
          r={radius}
          strokeDasharray={circumference}
          strokeDashoffset={circumference * (1 - value)}
          transform="rotate(-90 8 8)"
        />
      </svg>
    </>
  );
}

/// A chip's kept thumbnail; a copy pasted beside its original in the prompt (attachments.ts
/// inlineCopyId) draws the original's.
const keptThumbOf = (id: string) => keptThumb(id) ?? keptThumb(inlineCopyParent(id) ?? id);

/// A staged attachment's chip: the strip draws it, and so does the prompt for one placed in its text
/// (composer/inlineAttachments.tsx), with the same preview, open, play and remove.
type AttachmentChipProps = Parameters<typeof AttachmentChipPreview>[0];

/// A staged attachment's chip. Its preview draws inside a boundary: one that throws is the file's
/// plain chip instead (AttachmentPreviewBoundary.tsx), never a blank prompt or pane.
export function AttachmentChip(props: AttachmentChipProps) {
  return (
    <AttachmentPreviewBoundary
      attachment={props.attachment}
      fallback={<AttachmentFileFallback attachment={props.attachment} onRemove={props.onRemove} />}
    >
      <AttachmentChipPreview {...props} />
    </AttachmentPreviewBoundary>
  );
}

/// The chip a failed preview falls back to: the file's name, type and size, and its ×.
function AttachmentFileFallback({
  attachment,
  onRemove,
}: {
  attachment: ComposerAttachment;
  onRemove(id: string): void;
}) {
  const t = useT();
  return (
    <div
      className="acpmux-attachment acpmux-attachment-file acpmux-attachment-link"
      data-preview-failed="true"
      /* tooltip-allow: the full path is secondary detail for the file chip */
      title={attachment.path ?? attachment.name}
    >
      <FileAttachment
        file={{
          name: attachment.name,
          path: attachment.path,
          mimeType: attachment.mimeType,
          size: attachment.size > 0 ? attachment.size : undefined,
        }}
        remove={
          <button
            type="button"
            className="acpmux-attachment-remove"
            ref={revealControls}
            aria-label={t(ATTACHMENT_LABELS.removeAttachment, { name: attachment.name })}
            onClick={() => onRemove(attachment.id)}
          >
            <RemoveGlyph />
          </button>
        }
      />
    </div>
  );
}

function AttachmentChipPreview({
  attachment,
  codex = false,
  onRemove,
  onExpand,
  onKeepFile,
  originalFailed,
}: {
  attachment: ComposerAttachment;
  codex?: boolean;
  onRemove(id: string): void;
  onExpand?(id: string): void;
  /// A pasted chip sent as a .txt file instead (composer/pastedChips.ts `keepAsFile`).
  onKeepFile?(id: string): void;
  /// An image whose original failed to upload (`originalFailed`, why): it is uploaded again on its
  /// own, and the chip says so once that lasts (lasting.ts), with no Retry.
  originalFailed?: string;
}) {
  const t = useT();
  const language = usePaneLanguage();
  const openImage = useContext(ImageViewerContext);
  const [brokenSrc, setBrokenSrc] = useState<string>();
  // An original asked again for the house deadline (lasting.ts): only then the chip says so.
  const stillSavingOriginal = useLasting(Boolean(originalFailed));
  const [madeThumb, setMadeThumb] = useState<{ id: string; thumb: Thumb }>();
  const [failedThumbUrl, setFailedThumbUrl] = useState<string>();
  /// The image's natural size, scoped to its current src so repeated paste/delete cycles never reuse stale dimensions.
  const [measuredSize, setMeasuredSize] = useState<{ src: string; width: number; height: number }>();
  const imgRef = useRef<HTMLImageElement>(null);
  const videoPlayer = useAttachedVideoPlayer(attachment.path, attachment.name, attachment.video);
  // Disk images send as links. Only their mounted chip requests a preview.
  const path =
    attachment.kind === "link" && !attachment.saved && attachment.path?.startsWith("/")
      ? linkedImagePath({ path: attachment.path, mimeType: attachment.mimeType })
      : undefined;
  const fresh = attachment[localImagePreview];
  const cachedLinkedPreview = (
    forPath: string,
  ): { path: string; src?: string; thumb?: Thumb; size?: { width: number; height: number } } | undefined => {
    const entry = sentImageEntry(`file:${forPath}`);
    if (!entry) return undefined;
    return {
      path: forPath,
      src: entry.src,
      ...(entry.size ? { size: entry.size } : {}),
      ...(entry.thumbnail && entry.size ? { thumb: { url: entry.src, ...entry.size } } : {}),
    };
  };
  const [linkedPreview, setLinkedPreview] = useState<
    { path: string; src?: string; thumb?: Thumb; size?: { width: number; height: number } } | undefined
  >(() => (path ? cachedLinkedPreview(path) : undefined));
  useEffect(() => {
    if (!path) return;
    const id = `file:${path}`;
    if (!fresh) {
      const existing = cachedLinkedPreview(path);
      if (existing) {
        // Hold the cached entry in component state so LRU eviction in imageEntries cannot blank a mounted chip.
        setLinkedPreview((current) => (current?.path === path && current.src === existing.src ? current : existing));
        return;
      }
    }
    let showing = true;
    const preview = fresh
      ? fresh().then((made) => {
          // Prime the sent-image cache even if the composer unmounts on Enter before the worker settles.
          if (made) {
            keepSentImage(id, {
              src: made.url,
              size: { width: made.width, height: made.height },
              thumbnail: true,
            });
          }
          return { path, src: made?.url, thumb: made };
        })
      : loadSentImage(id, () => readLinkedImage(path)).then((entry) => ({
          path,
          src: entry?.src,
          ...(entry?.size ? { size: entry.size } : {}),
          ...(entry?.thumbnail && entry.size ? { thumb: { url: entry.src, ...entry.size } } : {}),
        }));
    void preview.then((result) => {
      if (showing) setLinkedPreview(result);
    });
    return () => {
      showing = false;
    };
  }, [path, fresh]);
  const drawn = path && linkedPreview?.path === path ? linkedPreview : path ? cachedLinkedPreview(path) : undefined;
  const pathPreview = drawn?.src;
  const kept = keptThumbOf(attachment.id);
  const candidateThumb = (madeThumb?.id === attachment.id ? madeThumb.thumb : undefined) ?? kept;
  const usableThumb = candidateThumb && candidateThumb.url !== failedThumbUrl ? candidateThumb : undefined;
  const displayedThumb = drawn?.thumb ?? usableThumb;
  const embeddedImage = attachment.kind === "image" && Boolean(attachment.data);
  const isImage = embeddedImage || Boolean(pathPreview);
  const rawSource = isImage ? (pathPreview ?? `data:${attachment.mimeType};base64,${attachment.data}`) : undefined;
  const broken = Boolean(rawSource && brokenSrc === rawSource);
  const image = isImage && !broken;
  const source = image ? rawSource : undefined;
  const imgSrc = displayedThumb?.url ?? source;
  const currentSize = imgSrc && measuredSize?.src === imgSrc ? measuredSize : undefined;
  const knownSize = displayedThumb ?? drawn?.size ?? currentSize ?? (source ? knownImageSize(source) : undefined);
  useLayoutEffect(() => {
    const el = imgRef.current;
    if (!el || !imgSrc || displayedThumb || !el.complete) return;
    const { naturalWidth: width, naturalHeight: height } = el;
    if (!width || !height) return;
    setMeasuredSize((prev) =>
      prev?.src === imgSrc && prev.width === width && prev.height === height ? prev : { src: imgSrc, width, height },
    );
  }, [displayedThumb, imgSrc]);
  useEffect(() => {
    if (!embeddedImage || !source) return;
    // Decode the full data URL off-thread while staged so the sent bubble paints synchronously on frame 1.
    void decodeImage(source);
  }, [embeddedImage, source]);
  // A pasted image's name is WebKit's "image.png": show what it is instead (imageLabel.ts).
  const pasted = attachment.kind === "pasted";
  const name = isImage
    ? imageLabel(t, { name: attachment.name, ...knownSize })
    : pasted
      ? t(ATTACHMENT_LABELS.pastedText)
      : attachment.name;
  useEffect(() => {
    if (!image || !attachment.data || keptThumbOf(attachment.id)) return;
    let live = true;
    void thumbnail({ mimeType: attachment.mimeType, data: attachment.data }).then((made) => {
      if (live && made) setMadeThumb({ id: attachment.id, thumb: made });
    });
    return () => {
      live = false;
    };
  }, [attachment.data, attachment.id, attachment.mimeType, image]);
  // The app it came from, at the tile's top-right corner (composer/SourceBadge.tsx); the × takes
  // that corner while the pointer is on the tile, and the tooltip names the source.
  const from = useSourceLabel(attachment.source);
  const removeButton = (
    <button
      type="button"
      className="acpmux-attachment-remove"
      ref={revealControls}
      aria-label={t(ATTACHMENT_LABELS.removeAttachment, { name })}
      onClick={() => onRemove(attachment.id)}
    >
      <RemoveGlyph />
    </button>
  );
  const remove = (
    <>
      <SourceBadge source={attachment.source} />
      {removeButton}
    </>
  );
  // A picture's Copy (Leo, 2026-11-27: "i need to be able to copy images that i pasted"): its whole
  // image onto the pasteboard through the host (attachmentImageCopy.ts), the menu's first row.
  const copy =
    copiesAsImage(attachment) && !broken
      ? () => void copyAttachmentImage(attachment, imageLabel(t, { name: attachment.name })).catch(() => {})
      : undefined;
  // Its right-click menu: Copy for a picture, Open (or what a click does) where a click opens it,
  // and Remove (cx-2lm4).
  const menu = (
    open: (() => void) | undefined,
    chip: React.ReactNode,
    openLabel = t("image.open"),
    keep?: () => void,
  ) => (
    <ContextMenu
      className="acpmux-attachment-menu"
      items={[
        ...(copy ? [{ id: "copy", label: t("composer.menu.copy"), shortcut: "⌘C", onSelect: copy }] : []),
        ...(open ? [{ id: "open", label: openLabel, onSelect: open }] : []),
        ...(keep ? [{ id: "keep", label: t(ATTACHMENT_LABELS.keepPasted), onSelect: keep }] : []),
        {
          id: "remove",
          label: t(ATTACHMENT_LABELS.removeAttachment, { name }),
          separatorBefore: Boolean(copy || open || keep),
          onSelect: () => onRemove(attachment.id),
        },
      ]}
    >
      {chip}
    </ContextMenu>
  );
  const open =
    openImage && (source || (fresh && path))
      ? () => {
          // A fresh or cached worker thumbnail is cropped. The viewer asks for the full image only on an explicit open.
          if (path && (fresh || drawn?.thumb)) {
            void readLinkedImage(path).then((full) => {
              const expanded = full ?? source;
              if (expanded) openImage(expanded, name, path);
            });
          } else if (source) openImage(source, name, path);
        }
      : undefined;
  const ratio = useDraftRatio(attachment[localDraftShape]);
  if (ratio === 0) return null;
  const resolvedRatio = knownSize ? thumbRatio(knownSize.width, knownSize.height) : ratio;
  // The strip's width for the draft's shape; a thumbnail in the text sets --acpmux-thumb-width to its
  // own (markdownField.css), and its picture keeps the shape so it is its size before it decodes.
  // Real thumbnail or decoded image dimensions always supersede the pre-load draft ratio so a late
  // header read (3-frame fallback to 1:1) or headerless format never traps a wide/tall image in a
  // 120×120 grey square.
  const localShape = ratio
    ? { width: `var(--acpmux-thumb-width, clamp(48px, var(--acpmux-attach-height) * ${resolvedRatio}, 128px))` }
    : undefined;
  const localGlyphShape = ratio
    ? {
        width: `var(--acpmux-thumb-width, clamp(48px, var(--acpmux-attach-height) * ${ratio}, 128px))`,
        "--acpmux-thumb-ratio": String(ratio),
      }
    : undefined;
  const imageTileShape = knownSize
    ? { ...localShape, ...imageShape(knownSize) }
    : ratio
      ? { ...localGlyphShape, aspectRatio: String(ratio) }
      : undefined;
  if (path && !pathPreview && (!drawn || fresh)) {
    return menu(
      open,
      <div
        className="acpmux-attachment acpmux-attachment-image"
        // The glyph tile has no picture to take its size from: in the text it is the box its picture
        // lands in (markdownField.css `[data-glyph]`), from the draft's shape.
        data-glyph=""
        style={localGlyphShape}
        /* tooltip-allow: the image tile shows its glyph while its preview loads */ title={withSourceLabel(name, from)}
      >
        {open ? (
          <button
            type="button"
            className="acpmux-attachment-open"
            aria-label={t(ATTACHMENT_LABELS.openAttachment, { name })}
            onClick={open}
          >
            <ImageIcon size={16} />
          </button>
        ) : (
          <ImageIcon size={16} />
        )}
        {remove}
      </div>,
    );
  }
  if (image && source) {
    const img = (
      <img
        ref={imgRef}
        alt={name}
        // A drag moves the chip along the strip (stripReorder.ts), never the picture out as a file.
        draggable={false}
        // Its thumbnail's shape before it decodes, so the chip is its final width from its first frame.
        // Real thumbnail or decoded dimensions supersede any 1:1 pre-load draft fallback.
        style={imageTileShape}
        src={displayedThumb?.url ?? source}
        // A kept thumbnail that no longer draws (its blob URL gone) falls back to the image's own
        // bytes at once; only those failing too is a broken image.
        onError={() => {
          if (displayedThumb && displayedThumb === usableThumb) setFailedThumbUrl(displayedThumb.url);
          else if (rawSource) setBrokenSrc(rawSource);
        }}
        onLoad={(event) => {
          const { naturalWidth: width, naturalHeight: height } = event.currentTarget;
          // An image that decodes to no pixels draws nothing: it failed too.
          if (!width || !height) {
            if (rawSource) setBrokenSrc(rawSource);
            return;
          }
          const natural = displayedThumb
            ? { width: displayedThumb.width, height: displayedThumb.height }
            : { width, height };
          markDrawn(displayedThumb?.url ?? source, natural);
          // Mark the sent data URL drawn too: the user already saw this image in the composer, so the
          // sent bubble should not fade it in again from opacity 0 on transition from New Tab.
          if (embeddedImage && source) markDrawn(source, natural);
          if (path) rememberImageSize({ id: `file:${path}` }, natural);
          if (!displayedThumb && imgSrc) {
            setMeasuredSize((prev) =>
              prev?.src === imgSrc && prev.width === width && prev.height === height
                ? prev
                : { src: imgSrc, width, height },
            );
          }
        }}
      />
    );
    return menu(
      open,
      <div
        className="acpmux-attachment acpmux-attachment-image"
        style={localShape}
        /* tooltip-allow: an image thumbnail shows no name */ title={withSourceLabel(name, from)}
      >
        {open ? (
          <button
            type="button"
            className="acpmux-attachment-open"
            aria-label={t(ATTACHMENT_LABELS.openAttachment, { name })}
            onClick={open}
          >
            {img}
          </button>
        ) : (
          img
        )}
        {stillSavingOriginal && (
          <output
            className="acpmux-attachment-original-still"
            aria-label={t(ATTACHMENT_LABELS.stillUploadingOriginal, { name })}
            /* tooltip-allow: the mark is a glyph; the tooltip says what is still uploading and why */
            title={`${t(ATTACHMENT_LABELS.stillUploadingOriginal, { name })}\n${originalFailed}`}
          >
            <Spinner loading size={12} />
          </output>
        )}
        {remove}
      </div>,
    );
  }
  // An image the engine could not draw says so in its slot, instead of an empty tile or a bare
  // file name; its × still removes it. Drawing the same bytes again draws nothing more, so it has no
  // Retry (a kept thumbnail that failed falls back to the bytes themselves first: `onError` above).
  if (embeddedImage) return menu(undefined, <BrokenImageChip remove={remove} />);
  // A huge paste (pastedText.ts): a compact chip that opens its whole text, Edit in Prompt and Keep
  // as .txt in the opened view (PastedTextChip.tsx). Its menu keeps both too.
  if (pasted) {
    const text = attachment.text ?? "";
    const expand = onExpand ? () => onExpand(attachment.id) : undefined;
    const keep = onKeepFile ? () => onKeepFile(attachment.id) : undefined;
    const label = `${name} · ${pastedSize(t, language, text)}`;
    return menu(
      expand,
      <PastedTextChip
        host="strip"
        text={text}
        name={name}
        accessibleName={`${attachment.name || pasteName(text)}, ${label}`}
        remove={remove}
        {...(expand ? { onEdit: expand } : {})}
        {...(keep ? { onKeep: keep } : {})}
      />,
      t(ATTACHMENT_LABELS.editPasted),
      keep,
    );
  }
  // A browser pick (browserPickModel.ts): its number and comment over the element, one chip with its
  // crop inside, opening its whole card in place (BrowserPickChip.tsx).
  if (attachment.kind === "text" && attachment.text !== undefined && isBrowserPick(attachment))
    return menu(
      undefined,
      <BrowserPickChip host="strip" name={attachment.name} text={attachment.text} remove={remove} />,
    );
  // An inspector pick (uiPickModel.ts): the element and a snippet of its text, opening its whole
  // report in place (UIPickChip.tsx).
  if (attachment.kind === "text" && attachment.text !== undefined && isUIPick(attachment))
    return menu(undefined, <UIPickChip host="strip" name={attachment.name} text={attachment.text} remove={remove} />);
  // A text file (attachments.ts readAttachment) or a picked selection: the same page of its first
  // lines, under its name and line count.
  if (attachment.kind === "text" && attachment.text !== undefined) {
    const lines = pasteLines(attachment.text);
    const label = `${attachment.name} · ${t(ATTACHMENT_LABELS.pastedLines, { n: lines, count: intl.NumberFormat(language).format(lines) })}`;
    return menu(
      undefined,
      <div
        className="acpmux-attachment acpmux-attachment-pasted acpmux-text-card"
        data-text-kind="file"
        /* tooltip-allow: the card cuts a long name; the tooltip has it whole */
        title={attachment.path ?? attachment.name}
      >
        <span className="acpmux-attachment-pasted-open">
          <TextAttachmentCard text={attachment.text} label={label} />
        </span>
        {remove}
      </div>,
    );
  }
  if (attachment.kind === "document" && attachment.data) {
    return menu(
      undefined,
      <PdfAttachmentChip
        attachment={{ ...attachment, kind: "document", data: attachment.data }}
        remove={remove}
        codex={codex}
      />,
    );
  }
  // A video goes as its path too, with its poster and length once the host read them; a click plays it
  // in the pane, streamed from its path (VideoAttachmentTile.tsx useAttachedVideoPlayer); in a chat on
  // another machine, from its upload there. One the host could not read (or never asked: a chat on
  // another machine) keeps the square with its play glyph and no poster; Quick Look plays it from its
  // path when the pane may not, and one nothing can play says so on its tile.
  if (isVideoAttachment(attachment)) {
    const play = videoPlayer.play;
    return (
      <>
        {menu(
          play,
          <VideoAttachmentTile
            id={attachment.id}
            name={attachment.name}
            title={withSourceLabel(attachment.name, from)}
            video={attachment.video}
            shape={ratio ?? chipVideoRatio(attachment)}
            remove={remove}
            onPlay={play}
            unplayable={videoPlayer.unplayable}
          />,
          t("media.play"),
        )}
        {videoPlayer.viewer}
      </>
    );
  }
  return menu(
    undefined,
    <div
      className="acpmux-attachment acpmux-attachment-file acpmux-attachment-link"
      data-saved={attachment.saved || undefined}
      /* tooltip-allow: the full path is secondary detail for the file chip */
      title={withSourceLabel(attachment.path, from)}
    >
      <FileAttachment
        file={{
          ...attachment,
          // Native path-only choices have no byte count; do not invent a zero-byte file.
          size: attachment.mimeType || attachment.size > 0 ? attachment.size : undefined,
        }}
        remove={removeButton}
      />
    </div>,
  );
}

/// An image the engine could not draw: it says so in its slot, instead of an empty tile or a bare file
/// name; its × still removes it. No Retry: the same bytes draw the same way again. The strip's chip
/// and the prompt's (composer/inlineAttachments.tsx) both draw this one.
export function BrokenImageChip({ remove }: { remove: React.ReactNode }) {
  const t = useT();
  return (
    <div className="acpmux-attachment acpmux-attachment-image acpmux-attachment-image-failed">
      <ImageIcon size={16} className="acpmux-attachment-failed-icon" />
      <span className="acpmux-attachment-failed-text">{t("image.failed")}</span>
      {remove}
    </div>
  );
}

function PdfAttachmentChip({
  attachment,
  remove,
  codex,
}: {
  attachment: ComposerAttachment & { kind: "document"; data: string };
  remove: React.ReactNode;
  codex: boolean;
}) {
  const t = useT();
  const [pdfOpen, setPdfOpen] = useState(false);
  const close = useRef<HTMLButtonElement>(null);
  // `frame-src` intentionally excludes data/blob URLs. Keep the inline preview deterministic and
  // open the original bytes in a native browser tab from the modal instead of weakening CSP.
  const [pdfUrl, setPdfUrl] = useState<string>();
  useEffect(() => {
    if (!pdfOpen) {
      setPdfUrl(undefined);
      return;
    }
    try {
      const bytes = Uint8Array.from(atob(attachment.data), (char) => char.charCodeAt(0));
      const url = URL.createObjectURL(new Blob([bytes], { type: "application/pdf" }));
      setPdfUrl(url);
      return () => URL.revokeObjectURL(url);
    } catch {
      setPdfUrl(undefined);
      return;
    }
  }, [attachment.data, pdfOpen]);
  const pageLabel = attachment.pageCount === undefined ? "PDF" : `${attachment.pageCount}p`;
  const deliveryLabel = codex ? `${pageLabel} · ${t(ATTACHMENT_LABELS.sentAsFileForCodex)}` : pageLabel;
  return (
    <>
      <div
        className={`acpmux-attachment acpmux-attachment-document${remove ? " ui-reveal-host" : ""}`}
        data-reveal-overlap={remove ? "" : undefined}
        data-page-count={attachment.pageCount ?? undefined}
      >
        <button
          type="button"
          className="acpmux-attachment-document-open"
          aria-label={t(ATTACHMENT_LABELS.openAttachment, { name: attachment.name })}
          onClick={() => setPdfOpen(true)}
        >
          <PdfSheetPreview />
        </button>
        <span className="acpmux-attachment-document-meta">
          <FileDoc size={16} />
          <span className={`acpmux-attachment-document-name${remove ? " ui-reveal-text" : ""}`}>{attachment.name}</span>
          <span className="acpmux-attachment-document-pages">{deliveryLabel}</span>
        </span>
        {remove}
      </div>
      <Dialog
        open={pdfOpen}
        onOpenChange={setPdfOpen}
        label={t(ATTACHMENT_LABELS.openAttachment, { name: attachment.name })}
        className="ui-glass ui-glass-floats acpmux-pdf-viewer"
        initialFocus={close}
      >
        <div className="acpmux-pdf-viewer-bar">
          <span className="acpmux-image-viewer-title">{attachment.name}</span>
          <span className="acpmux-image-viewer-count">{deliveryLabel}</span>
          <button
            type="button"
            className="acpmux-image-viewer-action"
            ref={close}
            aria-label={t("image.close")}
            onClick={() => setPdfOpen(false)}
          >
            <Close />
          </button>
        </div>
        <div className="acpmux-pdf-viewer-preview">
          <PdfSheetPreview large />
        </div>
        {pdfUrl && (
          <a
            className="acpmux-pdf-viewer-open"
            href={pdfUrl}
            target="_blank"
            rel="noreferrer"
            aria-label={t(ATTACHMENT_LABELS.openAttachment, { name: attachment.name })}
          >
            <FileDoc size={16} />
            <span>{attachment.name}</span>
          </a>
        )}
      </Dialog>
    </>
  );
}

/** A CSP-safe PDF thumbnail; the original bytes remain available via the modal's open link. */
function PdfSheetPreview({ large = false }: { large?: boolean }) {
  return (
    <span className={`acpmux-pdf-sheet${large ? " is-large" : ""}`} aria-hidden="true">
      <span className="acpmux-pdf-sheet-fold" />
      <span className="acpmux-pdf-sheet-mark">PDF</span>
      <span className="acpmux-pdf-sheet-lines">
        <i />
        <i />
        <i />
        <i />
      </span>
    </span>
  );
}
