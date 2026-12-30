// A video a prompt sent, in its bubble's row of images (Leo, 2026-10-25: "also why dont we have
// previews of videos we should"): its poster (the first frame the agent got, read from acpmux as a
// sent image is), a glass play glyph and its length, at a sent image's height and its own shape, as
// the composer's tile drew it (composer/VideoAttachmentTile.tsx). A click plays it in place (Leo,
// 2026-11-02: "this i can't play a video preview inside cmux next? i feel like i should be able
// to"): the tile becomes the reply's player (chips/ReplyMedia.tsx MediaPlayer), playing with sound and
// its controls (scrub, mute, pause), with Expand and Open in tab. A double-click opens it large over
// the pane (VideoViewer), as a sent image opens in its viewer. The host grants the file
// (`media.load`, checked like any path) as a URL its scheme handler serves in byte ranges, so a file
// of any size streams. Quick Look plays it when the host will not grant it, and when the pane's
// player cannot play what it granted (Leo, 2026-11-03: "i can neither preview a vid in place nor
// have it pop up anymore"): a click always plays it somewhere, never falls back to the tile silently.
// A chat on another machine streams it from that machine (the host reads its ranges there). When
// nothing can play it (that machine refuses it, an older daemon, Quick Look refuses too), the tile
// says so (Leo, 2026-11-04: "i can neither preview a vid in place nor have it pop up anymore :("):
// a click never does nothing. A video sent without frames (sentVideos.ts) has no poster or length in
// the row: its tile reads them from the file (`video.info`, as the composer's chip does), at the size
// the row gave it, so nothing moves when they land; where the host cannot read it, the tile stays the
// square with its play glyph (Leo, 2026-11-06: "how come this didn't give a preview and only has
// file name?"). Its length is one line in the tile's bottom-right corner, or not drawn where a narrow
// bubble leaves it no room clear of the play glyph (composer/videoLengthFit.ts).
import { useContext, useEffect, useLayoutEffect, useMemo, useRef, useState, type CSSProperties } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT } from "../i18n";
import { callChipHost, tryChipHost } from "../chips/host";
import { lengthOf } from "../composer/videoPrompt";
import { useVideoLengthFit } from "../composer/videoLengthFit";
import { parseVideoInfo, type VideoInfo } from "../composer/videoAttachments";
import { MediaPlayer, VideoViewer } from "../chips/ReplyMedia";
import { loadPlayableMedia } from "../chips/replyMediaModel";
import { PlayTriangle } from "./icons";
import { useUnsettledHeight } from "./unsettledHeights";
import { useStableImage } from "./imageEntries";
import { TurnActionsContext } from "./turnActions";
import { noteVideoSize, type SentVideo } from "./sentVideos";
import { sentVideoSize } from "./userBubbleModel";
import { AttachmentPreviewBoundary } from "../composer/AttachmentPreviewBoundary";
import { FileAttachment } from "../FileAttachment";

/// Where a granted video plays: in place in the bubble, or large over the pane.
type Shown = { src: string; expanded: boolean };

/// `width` and `height`: the tile's box, by default its video's own shape under a sent image's rule
/// (userBubbleModel.ts `sentVideoSize`), which the row's estimate reads too. The poster fills it
/// whole, loaded or still loading: the box is the picture's shape within the composer chip's bounds
/// (composer/videoShape.ts VIDEO_RATIO), so it has no bands, and is cropped only past those bounds.
type SentVideoTileProps = { video: SentVideo; width?: number; height?: number };

/// A sent video's tile. One whose preview throws while it draws is the video's file chip instead
/// (composer/AttachmentPreviewBoundary.tsx): the message and the pane stay.
export function SentVideoTile(props: SentVideoTileProps) {
  return (
    <AttachmentPreviewBoundary
      attachment={props.video}
      fallback={
        <span className="cv-sent-video-failed" data-preview-failed="true">
          <FileAttachment file={{ name: props.video.name, path: props.video.path }} />
        </span>
      }
    >
      <SentVideoTilePreview {...props} />
    </AttachmentPreviewBoundary>
  );
}

function SentVideoTilePreview({ video: sent, ...box }: SentVideoTileProps) {
  const t = useT();
  const { video, sizing } = useReadVideo(sent);
  useUnsettledHeight((box.width === undefined || box.height === undefined) && sizing);
  const own = sentVideoSize(video);
  const width = box.width ?? own.width;
  const height = box.height ?? own.height;
  const [shown, setShown] = useState<Shown>();
  /// Nothing could play it: the pane's player was refused it and Quick Look too.
  const [unplayable, setUnplayable] = useState(false);
  const asked = useRef(0);
  const tile = useRef<HTMLButtonElement>(null);
  useVideoLengthFit(
    tile,
    video.length ? `${video.length}${unplayable ? " unplayable" : ""}${shown ? " shown" : ""}` : undefined,
  );
  const quickLook = (ask: number) =>
    void tryChipHost("video.quickLook", { src: video.path }).then((played) => {
      if (ask === asked.current) setUnplayable(!played);
    });
  const open = (expanded: boolean) => {
    if (shown) {
      setShown({ ...shown, expanded });
      return;
    }
    const ask = ++asked.current;
    void loadPlayableMedia(video.path).then((url) => {
      if (ask !== asked.current) return;
      if (url) {
        setUnplayable(false);
        setShown((current) => ({ src: url, expanded: current?.expanded || expanded }));
      } else quickLook(ask);
    });
  };
  // The pane's player could not play the granted file: the tile comes back and Quick Look plays it,
  // on the same click (the host keeps the person's gesture until a granting call spends it).
  const failed = () => {
    const ask = ++asked.current;
    setShown(undefined);
    quickLook(ask);
  };
  if (shown && !shown.expanded)
    return (
      <span className="cv-user__video-player" onDoubleClick={() => open(true)}>
        <MediaPlayer
          src={shown.src}
          source={video.path}
          kind="video"
          name={video.name}
          path={video.path}
          autoPlay
          onError={failed}
        />
      </span>
    );
  return (
    <>
      <button
        ref={tile}
        type="button"
        className="cv-user__video"
        // A send from the latest row lands its chip's copy here (sendMorph.ts).
        data-send-key={`path:${video.path}`}
        /* tooltip-allow: a video's poster shows no name */ title={video.name}
        aria-label={
          video.length ? t("composer.playVideo", { name: video.name, length: video.length }) : t("media.play")
        }
        // Its shape, so a short wide tile draws a smaller play glyph (conversation.css).
        style={{ width, "--sent-video-ratio": String(width / height) } as CSSProperties}
        onClick={() => open(false)}
        onDoubleClick={() => open(true)}
      >
        {video.poster ? (
          <Poster video={video} width={width} height={height} />
        ) : (
          <span
            className="cv-user__image-placeholder"
            aria-hidden="true"
            style={{ width, aspectRatio: `${width} / ${height}`, flexBasis: width }}
          />
        )}
        {unplayable ? (
          <output className="cv-user__video-unplayable" data-video-glyph="">
            {t("media.cantPlayHere")}
          </output>
        ) : (
          <span className="ui-glass cv-user__video-play" data-video-glyph="" aria-hidden="true">
            <PlayTriangle size={16} style={{ color: "inherit" }} />
          </span>
        )}
        {video.length && (
          <span className="cv-user__video-length" data-video-length="" aria-hidden="true">
            {video.length}
          </span>
        )}
      </button>
      {shown?.expanded && (
        <VideoViewer
          src={shown.src}
          name={video.name}
          autoPlay
          onError={failed}
          onClose={() => {
            asked.current++;
            setShown(undefined);
          }}
        />
      )}
    </>
  );
}

/// The host's reads of videos sent without frames, by path: each file read once per page, the most
/// recent READS_KEPT kept (a poster is a JPEG of at most 320 px).
const reads = new Map<string, Promise<VideoInfo | undefined>>();
const READS_KEPT = 64;

function readVideo(path: string): Promise<VideoInfo | undefined> {
  let read = reads.get(path);
  if (read) {
    reads.delete(path);
    reads.set(path, read);
  } else {
    // A refusal is not kept: a host not ready yet (a reload, a reconnect) is asked again by the next tile.
    read = callChipHost("video.info", { src: path }).then(
      (answer) => {
        const info = parseVideoInfo(answer);
        // A tile drawn again, and its row's estimate, take this box from the first frame.
        if (info) noteVideoSize(path, info);
        return info;
      },
      () => {
        reads.delete(path);
        return undefined;
      },
    );
    reads.set(path, read);
    if (reads.size > READS_KEPT) reads.delete(reads.keys().next().value!);
  }
  return read;
}

/// `video`, with the poster and length the host reads from its file when the row has no poster.
function useReadVideo(video: SentVideo): { video: SentVideo; sizing: boolean } {
  const [info, setInfo] = useState<{ path: string; info: VideoInfo | undefined }>();
  const needs = !video.poster;
  useEffect(() => {
    if (!needs) return;
    let live = true;
    void readVideo(video.path).then((read) => {
      if (live) setInfo({ path: video.path, info: read });
    });
    return () => {
      live = false;
    };
  }, [needs, video.path]);
  const settled = !needs || info?.path === video.path;
  const read = needs && info?.path === video.path ? info.info : undefined;
  const sizing = !settled && !(video.width && video.height) && !video.shape;
  const resolved = useMemo(() => {
    if (!read) return video;
    const next: typeof video = {
      ...video,
      length: video.length ?? lengthOf(read.durationMs),
      poster: { id: `${video.path}:poster`, mimeType: "image/jpeg", src: read.poster },
    };
    // Its own shape once read, when the row knew neither its size nor its chip's shape.
    if (!((video.width && video.height) || video.shape)) {
      next.width = read.width;
      next.height = read.height;
    }
    return next;
  }, [video, read]);
  return { video: resolved, sizing };
}

/// The waits before a poster whose read failed is read again, in ms; the last repeats while the tile
/// shows.
const posterRetry = { delaysMs: [2_000, 5_000, 15_000, 60_000] as readonly number[] };

/// The first frame: the pane's own bytes before acpmux's echo, else read by its id (imageEntries.ts).
/// A read that failed (the pane drew the chat before its connection had a session again, a restart to
/// update, a reconnect) is read again on its own: the tile has no Retry, and it stayed an empty tile
/// for good though acpmux keeps the frame (Leo, 2026-12-16: "and how come the video thumb previews
/// disappeared after i sent and after i restarted to update!?").
function Poster({ video, width, height }: { video: SentVideo; width: number; height: number }) {
  const { promptImage } = useContext(TurnActionsContext);
  const image = video.poster!;
  const shown = useStableImage(image.src ? { src: image.src } : { id: image.id, read: promptImage }, video);
  const retry = useRef(shown.retry);
  useLayoutEffect(() => {
    retry.current = shown.retry;
  });
  const tries = useRef(0);
  useEffect(() => {
    if (shown.status === "ready") tries.current = 0;
    if (shown.status !== "failed") return;
    const delays = posterRetry.delaysMs;
    const delay = delays[Math.min(tries.current++, delays.length - 1)]!;
    const start = Date.now();
    const dueAt = start + delay;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    let active = true;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const stop = () => {
      active = false;
      clear();
      unsubscribe?.();
      unsubscribe = undefined;
    };
    const trigger = () => {
      timer = undefined;
      if (!active) return;
      stop();
      retry.current();
    };
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        trigger();
        return;
      }
      // timeout: video poster retry backoff; hibernates while hidden.
      timer = setTimeout(trigger, left);
    };
    if (!isPageHidden()) arm(start);
    if (active) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (!active) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return stop;
  }, [shown.status, image.id]);
  // A poster never read (imageEntries.ts IMAGE_READ_MS) leaves the tile its plain slot with the play
  // glyph: the video still plays; only its picture is missing.
  if (shown.src === undefined)
    return (
      <span
        className="cv-user__image-placeholder"
        aria-hidden="true"
        style={{ width, aspectRatio: `${width} / ${height}`, flexBasis: width }}
      />
    );
  return (
    <img
      className={shown.fresh ? "cv-user__image cv-enter" : "cv-user__image"}
      src={shown.src}
      alt=""
      decoding={shown.decoded ? "sync" : "async"}
      width={video.width}
      height={video.height}
      // Its own shape at its width: a narrow column scales the poster down whole, never squeezed.
      style={{ width, aspectRatio: `${width} / ${height}` }}
      onLoad={shown.onLoad}
    />
  );
}
