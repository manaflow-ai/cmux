// A queued prompt's images, as a row of small thumbnails under its text (ComposerQueue.tsx), as
// Claude's and ChatGPT's apps draw a queued message's pictures (Leo, 2026-10-21: "do queued
// messages have pics?": acpmux kept and sent the screenshot, the row showed only its text). Each
// opens the image viewer; while the prompt is edited each has a remove control, and the edit then
// keeps only the images left.
//
// The row stays compact: one tile per attachment, never one per image block. A video's frames
// (composer/videoPrompt.ts, each a `<video> frame at <time>` image the agent reads) are one tile with
// its first frame, a play glyph and its length, and past one row of tiles the rest is one "+N"
// (Leo, 2026-11-05, after three screen recordings drew 23 frames in three rows over the composer:
// "uh this was a weird preview idk i guess i accidentally queued?"). Removing a video's tile in an
// edit drops all its frames.
import React, { useContext, useEffect, useRef, useState } from "react";
import type { PromptContentPart, QueuedPromptImage } from "./model";
import type { Translate } from "./i18n";
import { imageLabel } from "./imageLabel";
import { ImageViewerContext } from "./conversation/imageViewerContext";
import { formatDuration } from "./chips/replyMediaModel";
import { FileDoc, Folder, ImageIcon, PlayTriangle, Speaker } from "./conversation/icons";
import {
  QUEUED_TILES_SHOWN,
  type QueuedFileAttachment,
  type QueuedTile,
  type QueuedVideo,
  queuedFileAttachments,
  queuedTiles,
} from "./queuedImagesModel";
import { RemoveGlyph } from "./composer/RemoveGlyph";
import { useVideoLengthFit } from "./composer/videoLengthFit";
import { signed } from "../../ui/Typography";
import { ContextMenu } from "../../ui/ContextMenu";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { dataUrl } from "./conversation/imageViewerModel";
import { postNative } from "./native";
import { readLinkedImage } from "./chips/host";
import { sentImageEntry } from "./conversation/imageEntries";

/// How many times a failed read is tried again, and the first wait (it doubles each time).
export const READ_RETRIES = 4;
export const READ_RETRY_MS = 1000;

export function QueuedImages({
  images,
  videos,
  inlineParts,
  dropped,
  t,
  read,
  onRemove,
  onLeave,
  onCancel,
}: {
  images: readonly QueuedPromptImage[];
  /// The prompt's videos in order (its parts' `video`), for their tiles.
  videos?: readonly QueuedVideo[];
  /// The prompt's inline/strip parts, for linked image thumbnails and non-image attachment chips.
  inlineParts?: readonly PromptContentPart[];
  /// While the prompt is edited: the images removed so far. Their tiles go, and the rest keep the
  /// videos they had (each video's tile is made from all the prompt's images first).
  dropped?: ReadonlySet<string>;
  t: Translate;
  /// Reads an image acpmux keeps by its id (`_acpmux/attachment`), for one the pane has no bytes for.
  read?(id: string): Promise<string | undefined>;
  /// While the prompt is edited: drops the image from it. Absent otherwise.
  onRemove?(id: string): void;
  /// While the prompt is edited: focus left the remove controls for somewhere outside the row, which
  /// saves the edit as a blur of its field does.
  onLeave?(): void;
  /// While the prompt is edited: Esc on an image or its remove control, which cancels the edit as
  /// Esc in its field does.
  onCancel?(): void;
}) {
  const editing = onRemove !== undefined;
  // Esc cancelled the edit: the blur its focus move brings is not a save.
  const cancelled = useRef(false);
  const escape = editing
    ? (event: React.KeyboardEvent) => {
        if (event.key !== "Escape" || event.nativeEvent.isComposing) return;
        event.preventDefault();
        event.stopPropagation();
        cancelled.current = true;
        onCancel?.();
        cancelled.current = false;
      }
    : undefined;
  const allTiles = queuedTiles(images, videos, inlineParts);
  const tiles = dropped?.size
    ? allTiles.filter((t) => (t.kind === "video" ? !t.ids.every((id) => dropped.has(id)) : !dropped.has(t.image.id)))
    : allTiles;
  const files = queuedFileAttachments(inlineParts, videos, images);
  if (tiles.length === 0 && files.length === 0) return null;
  // While edited, every tile shows, so each can be removed.
  const capped = !editing && tiles.length > QUEUED_TILES_SHOWN;
  const shown = capped ? tiles.slice(0, QUEUED_TILES_SHOWN - 1) : tiles;
  const more = tiles.length - shown.length;
  // Files are capped like the tiles: a message queued with a folder's worth of files draws a few and a count.
  const filesCapped = files.length > QUEUED_TILES_SHOWN;
  const shownFiles = filesCapped ? files.slice(0, QUEUED_TILES_SHOWN - 1) : files;
  const moreFiles = files.length - shownFiles.length;
  const seenTileIds = shown.length > 1 ? new Map<string, number>() : undefined;
  return (
    <span
      className="acpmux-queued-images"
      onBlur={(event) => {
        if (cancelled.current) return;
        // Staying in the row is the field or another image control; the row itself is leaving.
        const to = event.relatedTarget;
        const row = event.currentTarget.parentElement;
        if (!editing || (to instanceof Node && to !== row && row?.contains(to))) return;
        // Focus moving to another element of the page, or a click on none; not the window losing it.
        if (to || document.hasFocus()) onLeave?.();
      }}
    >
      {shown.length > 0 && (
        <span className="acpmux-queued-tiles">
          {shown.map((tile) => {
            const image = tile.kind === "video" ? tile.poster : tile.image;
            const copy = seenTileIds ? (seenTileIds.get(image.id) ?? 0) : 0;
            if (seenTileIds) seenTileIds.set(image.id, copy + 1);
            return (
              <QueuedImage
                // The same picture attached twice has one id, so its copies count up to keep keys unique
                // (removing it drops every copy: the edit keeps images by id).
                key={`${image.id}-${copy}`}
                image={image}
                linkedPath={tile.kind === "image" ? tile.linkedPath : undefined}
                video={tile.kind === "video" ? tile : undefined}
                t={t}
                read={read}
                editing={editing}
                onEscape={escape}
                // An image acpmux has not named yet (sent a moment ago) cannot be kept or dropped by id.
                onRemove={
                  onRemove && !image.local
                    ? () => (tile.kind === "video" ? tile.ids : [image.id]).forEach((id) => onRemove(id))
                    : undefined
                }
              />
            );
          })}
        </span>
      )}
      {more > 0 && <span className="acpmux-queued-images-more">{signed(t("multiplayer.more", { count: more }))}</span>}
      {files.length > 0 && (
        <span className="acpmux-queued-files">
          {shownFiles.map((file) => (
            <QueuedFileChip key={file.key} file={file} />
          ))}
          {moreFiles > 0 && (
            <span className="acpmux-queued-images-more">{signed(t("multiplayer.more", { count: moreFiles }))}</span>
          )}
        </span>
      )}
    </span>
  );
}

const WIN_DRIVE_RE = /^[a-zA-Z]:[\\/]/;

function isFilesystemPath(path: string): boolean {
  return path.startsWith("/") || path.startsWith("~") || WIN_DRIVE_RE.test(path);
}

function QueuedFileChip({ file }: { file: QueuedFileAttachment }) {
  const folder = file.kind === "file" && file.name.endsWith("/");
  const icon =
    file.kind === "image" ? (
      <ImageIcon size={12} />
    ) : file.kind === "audio" ? (
      <Speaker size={12} />
    ) : folder ? (
      <Folder size={12} />
    ) : (
      <FileDoc size={12} />
    );
  return (
    <span
      className="acpmux-queued-file"
      data-attachment-kind={file.kind}
      /* tooltip-allow: chip filename may truncate; full path or name is secondary detail */
      title={file.path ?? file.name}
    >
      {icon}
      <span className="acpmux-queued-file-name">{file.name}</span>
    </span>
  );
}

function QueuedImage({
  image,
  linkedPath,
  video,
  t,
  read,
  editing,
  onEscape,
  onRemove,
}: {
  image: QueuedPromptImage;
  /// A local image file path (pasted/dropped file or original link) loaded via the host when not already primed.
  linkedPath?: string;
  /// The video this tile stands for: `image` is its first frame.
  video?: Extract<QueuedTile, { kind: "video" }>;
  t: Translate;
  read?(id: string): Promise<string | undefined>;
  editing: boolean;
  /// While the prompt is edited: Esc on the image or its remove control cancels the edit, as Esc in
  /// its field does.
  onEscape?(event: React.KeyboardEvent): void;
  onRemove?(): void;
}) {
  // While the prompt is edited its field keeps focus, so a click on an image does not end the edit
  // (it saves on blur).
  const keepFocus = editing ? (event: React.MouseEvent) => event.preventDefault() : undefined;
  const openImage = useContext(ImageViewerContext);
  const [loaded, setLoaded] = useState<{ id: string; src?: string }>();
  const primed = linkedPath ? sentImageEntry(image.id)?.src : undefined;
  const src = image.src ?? primed ?? (loaded?.id === image.id ? loaded.src : undefined);
  const canLoadLinked = Boolean(linkedPath && isFilesystemPath(linkedPath));
  // Whether its picture drew, for chat_state (queuedRowsState.ts): the slot says how far it got.
  const [drawn, setDrawn] = useState<{ src: string; ok: boolean }>();
  const reading = !image.src && !primed && (linkedPath ? canLoadLinked : read !== undefined) && loaded?.id !== image.id;
  const thumbnail = !src
    ? reading
      ? "reading"
      : "missing"
    : drawn?.src !== src
      ? "loading"
      : drawn?.ok
        ? "loaded"
        : "failed";
  // A read that fails (acpmux slow or paused, the link down for a moment) is tried again a few
  // times: a tile must not stay blank for good because one read missed (Leo, 2026-11-27: blank
  // gray tiles under a queued message). Its slot reads "missing" meanwhile, as before.
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    if (image.src || primed) return;
    let live = true;
    let retry: ReturnType<typeof setTimeout> | undefined;
    let retryAt: number | undefined;
    let stopVisibility: (() => void) | undefined;
    if (linkedPath) {
      if (!canLoadLinked) return;
      readLinkedImage(linkedPath).then(
        (url) => live && setLoaded({ id: image.id, ...(url ? { src: url } : {}) }),
        () => live && setLoaded({ id: image.id }),
      );
      return () => {
        live = false;
      };
    }
    if (!read) return;
    const armRetry = () => {
      if (!live || retry !== undefined || retryAt === undefined || isPageHidden()) return;
      const remaining = retryAt - Date.now();
      if (remaining <= 0) {
        retryAt = undefined;
        setAttempt(attempt + 1);
        return;
      }
      retry = setTimeout(() => ((retry = retryAt = undefined), live && setAttempt(attempt + 1)), remaining);
    };
    const failed = () => {
      if (!live) return;
      setLoaded({ id: image.id });
      if (attempt >= READ_RETRIES) return;
      retryAt = Date.now() + READ_RETRY_MS * 2 ** attempt;
      if (!stopVisibility) {
        stopVisibility = onPageVisibilityChange((hidden) => {
          if (!live || retryAt === undefined) return;
          if (hidden) retry = (clearTimeout(retry), undefined);
          else armRetry();
        });
      }
      armRetry();
    };
    read(image.id).then((url) => (url ? live && setLoaded({ id: image.id, src: url }) : failed()), failed);
    return () => {
      live = false;
      clearTimeout(retry);
      stopVisibility?.();
    };
  }, [image.id, image.src, primed, linkedPath, canLoadLinked, read, attempt]);
  const length = video?.durationMs ? formatDuration(video.durationMs / 1000) : undefined;
  const tile = useRef<HTMLButtonElement>(null);
  useVideoLengthFit(tile, length);
  const label = video
    ? video.name && length
      ? `${video.name}, ${length}`
      : video.name || length || ""
    : imageLabel(t, { name: image.name });
  // A linked image whose bytes aren't readable locally (remote/Cloud path, stand-in, or moved file)
  // falls back to a compact image chip instead of staying a blank gray square.
  if (linkedPath && !src && !reading) {
    return (
      <QueuedFileChip
        file={{
          key: image.id,
          kind: "image",
          name: label,
          mimeType: image.mimeType,
          ...(canLoadLinked ? { path: linkedPath } : {}),
        }}
      />
    );
  }
  // Its right-click menu: Copy for a picture (the host puts its file and bytes on the pasteboard,
  // conversation/imageMenuActions.ts; Leo, 2026-11-27: "i need to be able to copy images that i
  // pasted"), then Open.
  const items = src
    ? [
        ...(video
          ? []
          : [
              {
                id: "copy",
                label: t("composer.menu.copy"),
                onSelect: () =>
                  void dataUrl(src)
                    .then((url) => postNative("image.copy", { src: url, name: label }))
                    .catch(() => {}),
              },
            ]),
        { id: "open", label: video ? t("media.play") : t("image.open"), onSelect: () => openImage?.(src, label) },
      ]
    : [];
  const slot = (
    <span
      className="acpmux-queued-image-slot"
      data-image-id={image.id}
      data-thumbnail={thumbnail}
      data-video={video ? "" : undefined}
    >
      <button
        ref={tile}
        type="button"
        className="acpmux-queued-image"
        /* tooltip-allow: an image thumbnail shows no name */ title={label}
        aria-label={label || t("image.view")}
        disabled={!src}
        onMouseDown={keepFocus}
        // ui-allow: the edit's Esc, from an image (the field's Esc is QueuedEdit's).
        onKeyDown={onEscape}
        onClick={() => src && openImage?.(src, label)}
      >
        {src ? (
          <img
            src={src}
            alt=""
            decoding="async"
            onLoad={() => setDrawn({ src, ok: true })}
            onError={() => setDrawn({ src, ok: false })}
          />
        ) : (
          <span className="acpmux-queued-image-empty" />
        )}
        {/* One corner chip, the play glyph and the length, on the composer's video scrim
            (composerAttachments.css): a 36px tile has no room for a centred glyph as well. A tile too
            narrow for the length keeps the glyph alone (composer/videoLengthFit.ts). */}
        {video && (
          <span className="acpmux-attachment-video-length acpmux-queued-video" data-video-length="" aria-hidden="true">
            <PlayTriangle size={12} />
            {length && <span className="acpmux-queued-video-time">{length}</span>}
          </span>
        )}
      </button>
      {onRemove && (
        <button
          type="button"
          className="acpmux-queued-image-remove"
          aria-label={t("composer.removeAttachment", { name: label })}
          title={t("composer.removeAttachment", { name: label })}
          onMouseDown={keepFocus}
          // ui-allow: the edit's Esc, from an image's remove control (the field's Esc is QueuedEdit's).
          onKeyDown={onEscape}
          onClick={(event) => {
            // Removed from the keyboard: focus goes back to the edit's field, where Return saves.
            if (document.activeElement === event.currentTarget) {
              const field = event.currentTarget.closest(".acpmux-queued-images")?.parentElement;
              field?.querySelector<HTMLElement>(".acpmux-queued-edit")?.focus();
            }
            onRemove();
          }}
        >
          <RemoveGlyph />
        </button>
      )}
    </span>
  );
  return items.length ? (
    <ContextMenu asChild items={items}>
      {slot}
    </ContextMenu>
  ) : (
    slot
  );
}
