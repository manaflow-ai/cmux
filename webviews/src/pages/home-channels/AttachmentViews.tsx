// Attachments in a message and in the composer. A message shows its images as one grid (one image
// large, several in tiles, "+N" past four), each opening the lightbox (arrow keys move, Escape
// closes); a video plays inline with its poster and the browser's controls, and its Expand opens it
// in the same lightbox, paused until Play like the agent chat's large player (ReplyMedia
// VideoViewer); any other file is a row with its type, size and a download link. The composer shows each file it uploads as a tile
// with its progress where the work is (board principle 6) and a remove button on hover or focus.
import { createContext, useContext, useEffect, useMemo, useRef, useState } from "react";
import { VideoThumbnail } from "../../agent-session/acpmux/chips/ReplyMedia";
import "../../agent-session/acpmux/chips/chips.css";
import { Dialog } from "../../ui/Dialog";
import { DialogButton, keyedIconProps } from "../../ui/DialogButton";
import { KeyboardScope } from "../../ui/KeyboardScope";
import { useScrimClose } from "../../ui/scrimClose";
import type { Strings } from "../shared/i18n";
import { withAttachmentRetries } from "../shared/attachmentRetry";
import { AttachmentService, attachmentClass, formatBytes, type UploadProgress } from "./attachmentService";
import { HomeIcon } from "./icons";
import type { HomeAttachment } from "./types";
import "../../ui/motion/motion.css";

/** The page's attachment service (absent: attachments show as named rows only). */
export const AttachmentContext = createContext<AttachmentService | undefined>(undefined);

/** A page's own viewer for a message's media (the Messages page's picture viewer and View Larger).
 * Absent: pictures and videos open in the lightbox here. */
export interface AttachmentOpener {
  openImages(conversation: string, images: readonly HomeAttachment[], index: number): void;
  /** `video`: the bubble's player, which pauses; the viewer goes on from its time. */
  openVideo(conversation: string, part: HomeAttachment, video?: HTMLVideoElement): void;
}

export const AttachmentOpenContext = createContext<AttachmentOpener | undefined>(undefined);

/** Most image tiles shown in a message; the last one counts the rest. */
const GRID_TILES = 4;

/** A data URL (or URL) of one image variant: `src` once loaded, `failed` when this host cannot read
 * it (an owner without attachment reads here, a record that is gone). A read that fails is tried
 * again on its own a few times first (pages/shared/attachmentRetry.ts); `retry` reads it again
 * after that, and is undefined where no read can work (no attachment reads on this host). */
export function useImage(
  conversation: string,
  part: HomeAttachment,
  prefer: "preview" | "original",
): { src?: string; failed: boolean; retry?: () => void } {
  const service = useContext(AttachmentContext);
  const [state, setState] = useState<{ src?: string; failed: boolean }>({ failed: !service });
  const [attempt, setAttempt] = useState(0);
  const variant = prefer === "preview" && part.preview ? "preview" : "original";
  useEffect(() => {
    if (!service) return;
    let live = true;
    const load = () =>
      variant === "original" && !AttachmentService.inline(part.byteCount)
        ? service.url(conversation, part.hash, "original", part.name)
        : service.image(conversation, { hash: part.hash, variant });
    withAttachmentRetries(load).then(
      (src) => live && setState({ src, failed: false }),
      () => live && setState({ failed: true }),
    );
    return () => {
      live = false;
    };
  }, [service, conversation, part.hash, part.name, part.byteCount, variant, attempt]);
  const retry = service
    ? () => {
        setState({ failed: false });
        setAttempt((count) => count + 1);
      }
    : undefined;
  return { ...state, retry };
}

/** What a drag that starts on `part` does instead of the page's own drag: the host's drag of the
 * real file (Home: a Finder promise, HomePageAttachmentDrag.swift). Absent: no drag. */
export type AttachmentDragOut = (part: HomeAttachment) => void;

/** The drag props of an element that drags `part` out: the page's drag is cancelled at its start
 * and the host starts its own while the press is held. */
export function dragOutProps(part: HomeAttachment, onDragOut: AttachmentDragOut | undefined) {
  if (!onDragOut) return {};
  return {
    draggable: true,
    onDragStart: (event: { preventDefault(): void }) => {
      event.preventDefault();
      onDragOut(part);
    },
  };
}

/** A browser card's screenshot (an attachment record of the conversation); nothing while it loads or when this host cannot read it. */
export function CardScreenshot({
  conversation,
  image,
  alt,
}: {
  conversation: string;
  image: HomeAttachment;
  alt: string;
}) {
  const { src } = useImage(conversation, image, "original");
  if (!src) return null;
  return <img className="hc-card-shot" src={src} alt={alt} width={image.width} height={image.height} />;
}

/** The attachment parts of one message, grouped as they show. */
export function MessageAttachments({
  conversation,
  parts,
  strings,
  onDragOut,
}: {
  conversation: string;
  parts: readonly HomeAttachment[];
  strings: Strings;
  /** A drag on an attachment hands it to the host (to Finder, the Desktop, another app). */
  onDragOut?: AttachmentDragOut;
}) {
  const images = parts.filter((part) => attachmentClass(part.mimeType) === "image");
  const videos = parts.filter((part) => attachmentClass(part.mimeType) === "video");
  const files = parts.filter((part) => !images.includes(part) && !videos.includes(part));
  // The lightbox steps through what the message shows, in order: its images, then its videos.
  const media = [...images, ...videos];
  const [open, setOpen] = useState<number>();
  /** Each inline player by its index in `videos`: the lightbox takes over its position on Play and
   * hands its own back on close. */
  const inline = useRef(new Map<number, HTMLVideoElement>());
  const opener = useContext(AttachmentOpenContext);
  return (
    <div className="hc-attachments">
      {images.length > 0 && (
        <div className={`hc-att-grid n${Math.min(images.length, GRID_TILES)}`}>
          {images.slice(0, GRID_TILES).map((part, index) => (
            <ImageTile
              key={`${part.hash}:${index}`}
              conversation={conversation}
              part={part}
              single={images.length === 1}
              more={index === GRID_TILES - 1 ? images.length - GRID_TILES : 0}
              strings={strings}
              onOpen={() => (opener ? opener.openImages(conversation, images, index) : setOpen(index))}
              onDragOut={onDragOut}
            />
          ))}
        </div>
      )}
      {videos.map((part, index) => (
        <VideoPlayer
          key={`${part.hash}:${index}`}
          conversation={conversation}
          part={part}
          strings={strings}
          onDragOut={onDragOut}
          videoRef={(element) => {
            if (element) inline.current.set(index, element);
            else inline.current.delete(index);
          }}
          onExpand={() =>
            opener ? opener.openVideo(conversation, part, inline.current.get(index)) : setOpen(images.length + index)
          }
        />
      ))}
      {files.map((part, index) => (
        <FileRow
          key={`${part.hash}:${index}`}
          conversation={conversation}
          part={part}
          strings={strings}
          onDragOut={onDragOut}
        />
      ))}
      {open !== undefined && (
        <Lightbox
          conversation={conversation}
          items={media}
          index={open}
          inline={(index) => inline.current.get(index - images.length)}
          strings={strings}
          onIndex={setOpen}
          onClose={() => setOpen(undefined)}
        />
      )}
    </div>
  );
}

/** The box an image or video takes before its pixels arrive (no layout jump). */
function frame(
  part: Pick<HomeAttachment, "width" | "height">,
  maxWidth: number,
  maxHeight: number,
): { width: number; height: number } {
  const width = part.width ?? 4;
  const height = part.height ?? 3;
  const scale = Math.min(1, maxWidth / width, maxHeight / height);
  return { width: Math.round(width * scale), height: Math.round(height * scale) };
}

/** A message's only image: its own shape, at most 360 x 280 and never larger than the image, as a
 * width and an aspect ratio, so a narrow chat scales it down whole instead of keeping its height
 * and cropping or stretching it (https://github.com/manaflow-ai/cmux/issues/59858). */
export function singleImageStyle(part: Pick<HomeAttachment, "width" | "height">): {
  width: number;
  height: "auto";
  aspectRatio: string;
} {
  const { width, height } = frame(part, 360, 280);
  return { width, height: "auto", aspectRatio: `${width} / ${height}` };
}

function ImageTile({
  conversation,
  part,
  single,
  more,
  strings,
  onOpen,
  onDragOut,
}: {
  conversation: string;
  part: HomeAttachment;
  single: boolean;
  more: number;
  strings: Strings;
  onOpen(): void;
  onDragOut?: AttachmentDragOut | undefined;
}) {
  const { src, failed, retry } = useImage(conversation, part, "preview");
  const size = single ? singleImageStyle(part) : undefined;
  // A failed tile reads its image again on a click, and says so; never a tile that does nothing.
  const retries = failed && retry !== undefined;
  return (
    <button
      type="button"
      className={`hc-att-image${single ? " single" : ""}${src ? "" : failed ? " failed" : " loading"}`}
      style={size}
      data-attachment={part.hash}
      aria-label={retries ? `${strings.t("pending.retry")} ${part.name}` : part.name}
      /* tooltip-allow: a loaded image shows no name; the name shows only once it fails */
      title={part.name}
      disabled={failed && !retries}
      onClick={retries ? retry : onOpen}
      {...dragOutProps(part, onDragOut)}
    >
      {src && <img src={src} alt={part.name} draggable={false} />}
      {failed && (
        <span className="hc-att-unread">
          <span className="hc-att-name">{part.name}</span>
          <span className="hc-att-meta">{retries ? strings.t("pending.retry") : formatBytes(part.byteCount)}</span>
        </span>
      )}
      {more > 0 && <span className="hc-att-more">{strings.format("attachment.more", String(more))}</span>}
    </button>
  );
}

/** A video's playable link on the daemon's listener: `src` once had, `failed` when it cannot be
 * had. A link answers 10 minutes: a player that seeks later gets an error, and `renew` asks for a
 * new link once a minute at most; `resumeAt` is the position to go on from after it. */
function useVideoLink(conversation: string, part: HomeAttachment) {
  const service = useContext(AttachmentContext);
  const [state, setState] = useState<{ src?: string; failed: boolean }>({ failed: !service });
  /** The playback position to restore after a new link (the old one ended mid-play). */
  const resume = useRef<{ at: number; tried: number } | undefined>(undefined);
  useEffect(() => {
    if (!service) return;
    let live = true;
    service.url(conversation, part.hash, "original", part.name).then(
      (src) => live && setState({ src, failed: false }),
      () => live && setState({ failed: true }),
    );
    return () => {
      live = false;
    };
  }, [service, conversation, part.hash, part.name]);
  const renew = (video: HTMLVideoElement) => {
    if (!service || !state.src) return;
    const now = Date.now();
    if (resume.current && now - resume.current.tried < 60_000) return;
    resume.current = { at: video.currentTime, tried: now };
    service.url(conversation, part.hash, "original", part.name, true).then(
      (src) => setState({ src, failed: false }),
      () => undefined,
    );
  };
  return { ...state, renew, resumeAt: () => resume.current?.at };
}

function VideoPlayer({
  conversation,
  part,
  strings,
  videoRef,
  onExpand,
  onDragOut,
}: {
  conversation: string;
  part: HomeAttachment;
  strings: Strings;
  videoRef(element: HTMLVideoElement | null): void;
  onExpand(): void;
  onDragOut?: AttachmentDragOut | undefined;
}) {
  const { src, renew, resumeAt } = useVideoLink(conversation, part);
  const opener = useContext(AttachmentOpenContext);
  const posterSrc = usePoster(conversation, part);
  const size = frame(part, 480, 320);
  return (
    <figure className="hc-att-video ui-reveal-host" style={{ width: size.width }} data-attachment={part.hash}>
      {/* oxlint-disable-next-line jsx-a11y/media-has-caption -- a user's attached file; it has no caption track. */}
      <video
        ref={videoRef}
        data-attachment-video={part.hash}
        src={src}
        poster={posterSrc}
        controls
        preload="metadata"
        playsInline
        width={size.width}
        height={size.height}
        aria-label={part.name}
        onError={(event) => renew(event.currentTarget)}
        onDoubleClick={opener ? (event) => opener.openVideo(conversation, part, event.currentTarget) : undefined}
        onLoadedMetadata={(event) => {
          const at = resumeAt();
          if (at) event.currentTarget.currentTime = at;
        }}
      />
      <figcaption>
        {/* The name drags the clip out (the player keeps its own pointer for seeking). */}
        <span className="hc-att-name" {...dragOutProps(part, onDragOut)}>
          {part.name}
        </span>
        <span className="hc-att-meta">
          {[part.durationMs !== undefined ? duration(part.durationMs) : "", formatBytes(part.byteCount)]
            .filter(Boolean)
            .join(" · ")}
        </span>
        <button
          type="button"
          className="hc-att-expand"
          aria-label={strings.format("attachment.expand", part.name)}
          /* tooltip-allow: an icon-only button names itself on hover */
          title={strings.format("attachment.expand", part.name)}
          onClick={onExpand}
        >
          <HomeIcon name="expand" />
        </button>
        {src && (
          <a
            className="hc-att-download ui-reveal"
            href={src}
            download={part.name}
            aria-label={strings.format("attachment.download", part.name)}
          >
            <HomeIcon name="download" />
          </a>
        )}
      </figcaption>
    </figure>
  );
}

/** A video's poster image as a data URL. */
function usePoster(conversation: string, part: HomeAttachment): string | undefined {
  const service = useContext(AttachmentContext);
  const [src, setSrc] = useState<string>();
  useEffect(() => {
    if (!service || !part.poster) return;
    let live = true;
    service.image(conversation, { hash: part.hash, variant: "poster" }).then(
      (value) => live && setSrc(value),
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [service, conversation, part.hash, part.poster]);
  return src;
}

function FileRow({
  conversation,
  part,
  strings,
  onDragOut,
}: {
  conversation: string;
  part: HomeAttachment;
  strings: Strings;
  onDragOut?: AttachmentDragOut | undefined;
}) {
  const service = useContext(AttachmentContext);
  const extension = part.name.includes(".") ? part.name.slice(part.name.lastIndexOf(".") + 1).toUpperCase() : "";
  // The link could not be had (the daemon does not answer, the record is gone): the row says so,
  // and the button asks again, instead of a click that does nothing.
  const [failed, setFailed] = useState(false);
  const download = async () => {
    if (!service) return;
    setFailed(false);
    let url: string;
    try {
      url = await service.url(conversation, part.hash, "original", part.name);
    } catch {
      setFailed(true);
      return;
    }
    const anchor = document.createElement("a");
    anchor.href = url;
    anchor.download = part.name;
    anchor.rel = "noopener";
    anchor.click();
  };
  return (
    <div className="hc-att-file ui-reveal-host" data-attachment={part.hash} {...dragOutProps(part, onDragOut)}>
      <span className="hc-att-file-mark" aria-hidden>
        {extension.slice(0, 4) || <HomeIcon name="attach" />}
      </span>
      <span className="hc-att-file-text">
        <span className="hc-att-name">{part.name}</span>
        {failed ? (
          <span className="hc-att-meta is-failed" role="alert">
            {strings.t("attachment.downloadFailed")}
          </span>
        ) : (
          <span className="hc-att-meta">{formatBytes(part.byteCount)}</span>
        )}
      </span>
      {service && (
        <button
          type="button"
          className="hc-att-download ui-reveal"
          aria-label={strings.format("attachment.download", part.name)}
          onClick={() => void download()}
        >
          <HomeIcon name="download" />
        </button>
      )}
    </div>
  );
}

function Lightbox({
  conversation,
  items,
  index,
  inline,
  strings,
  onIndex,
  onClose,
}: {
  conversation: string;
  /** The message's images, then its videos. */
  items: readonly HomeAttachment[];
  index: number;
  /** The inline player of the video at `index`, if it is one. */
  inline(index: number): HTMLVideoElement | undefined;
  strings: Strings;
  onIndex(index: number): void;
  onClose(): void;
}) {
  const part = items[index];
  const isVideo = attachmentClass(part.mimeType) === "video";
  const step = (by: number) => onIndex((index + by + items.length) % items.length);
  const canStep = items.length > 1;
  const closeButton = useRef<HTMLButtonElement | null>(null);
  // A click beside the image or video closes, as in the agent chat's viewers (ui/scrimClose.ts).
  const scrim = useScrimClose(onClose);
  return (
    <Dialog
      open
      onOpenChange={(open) => !open && onClose()}
      label={part.name}
      className="hc-lightbox"
      backdropClassName="hc-lightbox-backdrop"
      initialFocus={closeButton}
    >
      <KeyboardScope
        className="hc-lightbox-body"
        handleKeyDown={(event) => {
          if (!canStep || (event.key !== "ArrowRight" && event.key !== "ArrowLeft")) return;
          event.preventDefault();
          step(event.key === "ArrowRight" ? 1 : -1);
        }}
      >
        <header className="hc-lightbox-bar">
          <span className="hc-att-name">{part.name}</span>
          <span className="hc-att-meta">
            {canStep ? `${index + 1} / ${items.length} · ` : ""}
            {formatBytes(part.byteCount)}
          </span>
          <span className="lg-spacer" />
          <DialogButton ref={closeButton} dialogKey="escape" className="hc-text-button" onClick={onClose}>
            {strings.t("lightbox.close")}
          </DialogButton>
        </header>
        {/* oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions */}
        <div className="hc-lightbox-stage" {...scrim.props}>
          {canStep && (
            <button
              type="button"
              className="hc-lightbox-step prev"
              {...keyedIconProps(strings.t("lightbox.previous"), "left")}
              onClick={() => step(-1)}
            >
              <HomeIcon name="chevronLeft" />
            </button>
          )}
          {isVideo ? (
            <LightboxVideo
              key={`${part.hash}:${index}`}
              conversation={conversation}
              part={part}
              inline={inline(index)}
              strings={strings}
            />
          ) : (
            <LightboxImage key={`${part.hash}:${index}`} conversation={conversation} part={part} />
          )}
          {canStep && (
            <button
              type="button"
              className="hc-lightbox-step next"
              {...keyedIconProps(strings.t("lightbox.next"), "right")}
              onClick={() => step(1)}
            >
              <HomeIcon name="chevronRight" />
            </button>
          )}
        </div>
      </KeyboardScope>
    </Dialog>
  );
}

function LightboxImage({ conversation, part }: { conversation: string; part: HomeAttachment }) {
  const { src } = useImage(conversation, part, "original");
  const { src: preview } = useImage(conversation, part, "preview");
  return (src ?? preview) ? <img src={src ?? preview} alt={part.name} /> : null;
}

/** A video large in the lightbox: the agent chat's player (ReplyMedia VideoThumbnail), paused with
 * its Play and length until Play, then with sound and the player's controls. Play takes over the
 * inline player (paused, its position carried over); leaving hands the position back. */
function LightboxVideo({
  conversation,
  part,
  inline,
  strings,
}: {
  conversation: string;
  part: HomeAttachment;
  inline: HTMLVideoElement | undefined;
  strings: Strings;
}) {
  const { src, failed, renew } = useVideoLink(conversation, part);
  const posterSrc = usePoster(conversation, part);
  const large = useRef<HTMLVideoElement | null>(null);
  const played = useRef(false);
  useEffect(
    () => () => {
      const element = large.current;
      if (!played.current || !element || !inline) return;
      const time = element.currentTime;
      if (Number.isFinite(time)) inline.currentTime = time;
    },
    [inline],
  );
  if (src)
    return (
      <span className="hc-lightbox-video">
        <VideoThumbnail
          src={src}
          name={part.name}
          onError={() => large.current && renew(large.current)}
          videoRef={(element) => {
            // Kept after unmount: leaving reads its last position.
            if (element) large.current = element;
          }}
          onPlay={(element) => {
            played.current = true;
            if (!inline || inline === element) return undefined;
            const time = inline.currentTime;
            // The large player is the one playing: the inline copy stops before it gains sound.
            inline.pause();
            return Number.isFinite(time) && time > 0 ? time : undefined;
          }}
        />
      </span>
    );
  return (
    <span className={`hc-lightbox-unread${failed ? " failed" : " loading"}`}>
      {posterSrc && <img src={posterSrc} alt={part.name} />}
      {failed && <output className="hc-att-meta">{strings.t("lightbox.videoUnavailable")}</output>}
    </span>
  );
}

function duration(ms: number): string {
  const seconds = Math.round(ms / 1000);
  const minutes = Math.floor(seconds / 60);
  return `${minutes}:${String(seconds % 60).padStart(2, "0")}`;
}

/** One file the composer uploads: its progress, then the part a send names. */
export interface PendingAttachment {
  id: string;
  file: File;
  /** A local picture of it while it uploads (a data URL of an image). */
  thumb?: string;
  progress: UploadProgress;
  part?: HomeAttachment;
  error?: string;
  /** A failed upload that trying again can fix: its item shows Retry. */
  retryable?: boolean;
}

/** The composer's files, above its field. */
export function AttachmentTray({
  items,
  strings,
  onRemove,
  onRetry,
}: {
  items: readonly PendingAttachment[];
  strings: Strings;
  onRemove(id: string): void;
  onRetry?(id: string): void;
}) {
  if (items.length === 0) return null;
  return (
    <ul className="hc-tray" aria-label={strings.t("attach.add")}>
      {items.map((item) => (
        <TrayItem
          key={item.id}
          item={item}
          strings={strings}
          onRemove={() => onRemove(item.id)}
          onRetry={onRetry && (() => onRetry(item.id))}
        />
      ))}
    </ul>
  );
}

function TrayItem({
  item,
  strings,
  onRemove,
  onRetry,
}: {
  item: PendingAttachment;
  strings: Strings;
  onRemove(): void;
  onRetry?(): void;
}) {
  const fraction = item.progress.total > 0 ? item.progress.sent / item.progress.total : 0;
  const percent = `${Math.round(fraction * 100)}%`;
  const state = item.error ? "failed" : item.part ? "done" : "uploading";
  const status =
    item.error ?? (item.part ? formatBytes(item.part.byteCount) : strings.format("attach.uploading", percent));
  const kind = useMemo(() => attachmentClass(item.file.type), [item.file.type]);
  return (
    <li className={`hc-tray-item ${state}`}>
      <span className="hc-tray-thumb" aria-hidden>
        {item.thumb ? <img src={item.thumb} alt="" /> : <HomeIcon name={kind === "video" ? "video" : "attach"} />}
      </span>
      <span className="hc-tray-text">
        <span className="hc-att-name">{item.file.name}</span>
        <span className="hc-att-meta" role={item.error ? "alert" : undefined}>
          {status}
        </span>
      </span>
      {state === "uploading" && (
        <span
          className="hc-tray-bar"
          // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a styled bar; <progress> cannot take the fill span.
          role="progressbar"
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={Math.round(fraction * 100)}
        >
          <span style={{ width: percent }} />
        </span>
      )}
      {state === "failed" && item.retryable && onRetry && (
        <button type="button" className="lg-link-button hc-tray-retry" onClick={onRetry}>
          {strings.t("pending.retry")}
        </button>
      )}
      <button
        type="button"
        className="hc-tray-remove"
        aria-label={strings.format("attach.remove", item.file.name)}
        // The prompt keeps the keyboard: Cmd-Z right after brings the file back.
        onMouseDown={(event) => event.preventDefault()}
        onClick={onRemove}
      >
        <HomeIcon name="close" />
      </button>
    </li>
  );
}
