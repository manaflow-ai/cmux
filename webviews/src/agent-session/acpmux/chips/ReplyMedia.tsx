// Video and audio in replies and tool output. The page loads no file itself: the host checks the
// path like a reply image (`media.load`) and answers a `cmux-agent://pane/__media/` URL that the
// pane's scheme handler serves in byte ranges (CSP `media-src 'self'`). A player mounts only
// once it nears the viewport and asks for metadata only, so a long transcript loads no media it
// does not show. A video first draws as its thumbnail (Leo 2026-10-21: "id like to be able to watch
// .mp4s direclty in cmux next"): its poster frame, a play button and its length. The pointer
// resting on it previews it muted; a click plays it with sound and controls. Expand shows it large
// over the pane (paused until Play), and Open in tab opens it in a tab the way a link opens (the host's link setting):
// a file in cmux's file pages, a web video in a cmux browser tab. Until the host answers, or when
// it will not play the file, the file shows as its name.
// Web media (a GitHub user attachment or an https media link, alone on its line, as an image or
// named in a sentence) follows `agentPane.images.remote` like a web image. Under `click` (the
// default) a source the host loads without a click (`clickFreeMediaSources`: a PR's clip on
// raw.githubusercontent.com, a GitHub user attachment) shows its player at once, holding the
// player's box while the host fetches it; any other site waits for Load in a one-line row, never an
// empty card (Lawrence, 2026-12-04: "can we handle videos better"). `never` shows its link only,
// `always` loads every site at once. The host fetches it under its network rules and plays a
// checked copy.
import { useCallback, useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type ReactNode } from "react";
import { Dialog } from "../../../ui/Dialog";

import { belowTabRowStyle, useTabRow } from "../header/tabRow";
import { useT } from "../i18n";
import { Close, Expand, OpenTab, PlayTriangle } from "../conversation/icons";
import { callChipHost } from "./host";
import { usePathInfo, useReplyPolicy } from "./linkStore";
import { useNearViewport } from "../useNearViewport";
import { isDeniedPath, pathName } from "./paths";
import { MEDIA_PREVIEW_DWELL, useHoverIntent } from "../../../ui/hoverIntent";
import { movedFrom, slidUnderStillPointer, trackPointerRest, type PointerPlace } from "../../../ui/scrollHover";
import { mediaPreviewAllowed } from "../../../ui/mediaPreviewPolicy";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { mediaKind } from "./mediaKind";
import {
  webURL,
  loadsMediaWithoutClick,
  mediaOpenRequest,
  formatDuration,
  loadPlayableMediaOutcome,
  webGranted,
  watchPlaybackStall,
} from "./replyMediaModel";
import { keyedIconProps } from "../../../ui/DialogButton";
import { useScrimClose } from "../../../ui/scrimClose";
import { CompareViewer, PlaybackBar, type CompareItem } from "./VideoPlayback";
import { onPlaybackKeyDown } from "./videoPlaybackKeys";
/// Asks the host for the URL `source` plays by: at once when `auto`, else on `load()` (a click). A
/// web load the page started by itself that the host declines only for want of a click (not a
/// click-free source after all, too large to fetch without one) is `declined`: it waits for Load and
/// never says it failed; any other refusal (gone, refused, not a video) is `failed`.
function useMediaLoad(source: string, auto: boolean) {
  const [src, setSrc] = useState(() => (webURL(source) ? webGranted.get(source) : undefined));
  const [state, setState] = useState<"idle" | "loading" | "declined" | "failed">("idle");
  const ask = useCallback(
    (byClick: boolean) => {
      setState("loading");
      void loadPlayableMediaOutcome(source, !byClick).then(({ src: url, declined }) => {
        if (url) {
          setSrc(url);
          setState("idle");
        } else setState(declined ? "declined" : "failed");
      });
    },
    [source],
  );
  useEffect(() => {
    if (auto && !src && state === "idle") ask(false);
  }, [auto, src, state, ask]);
  const load = useCallback(() => ask(true), [ask]);
  const fail = useCallback(() => {
    webGranted.delete(source);
    setSrc(undefined);
    setState("failed");
  }, [source]);
  return { src, state, load, fail };
}

/// `path` is a local file (absolute or from the session's folder); `fallback` is how it draws when
/// the pane will not play it.
export function ReplyMedia(props: { path: string; alt: string; fallback?: ReactNode }) {
  // Read only (a guest), the file is on the owner's machine: its name, and nothing asks the host
  // where it is or for its bytes.
  const readOnly = useTranscriptReadOnly();
  if (readOnly)
    return (
      <span className={`cv-media is-${mediaKind(props.path) ?? "video"}`}>
        <span className="cv-media__name">{props.alt || pathName(props.path)}</span>
      </span>
    );
  return <HostReplyMedia {...props} />;
}

function HostReplyMedia({ path, alt, fallback }: { path: string; alt: string; fallback?: ReactNode }) {
  const t = useT();
  const kind = mediaKind(path) ?? "video";
  const { info, answered } = usePathInfo(path);
  const place = info?.place;
  const loadable = answered && !isDeniedPath(path) && place !== "denied" && place !== "outside" && place !== "missing";
  const [frame, setFrame] = useState<HTMLSpanElement | null>(null);
  const near = useNearViewport(frame);
  const { src, state, load, fail } = useMediaLoad(path, near && loadable);
  const name = alt || pathName(path);
  if (src) return <MediaPlayer src={src} source={path} kind={kind} name={name} path={path} onError={fail} />;
  // A video that will load holds the player's box meanwhile (chips.css), as a web one does.
  const reserve = kind === "video" && state !== "failed" && loadable;
  return (
    <span ref={setFrame} className={`cv-media is-${kind}`} data-reserve={reserve || undefined}>
      {state === "failed" && fallback ? fallback : <span className="cv-media__name">{name}</span>}
      {state === "failed" && loadable && (
        <button type="button" className="cv-image-placeholder__load" onClick={load}>
          {kind === "audio" ? t("media.loadAudio") : t("media.loadVideo")}
        </button>
      )}
    </span>
  );
}

/// Web media at `url`; `fallback` is its link, for `never` and a failed load.
export function RemoteMedia(props: { url: string; alt: string; fallback?: ReactNode }) {
  // Read only, media the owner's machine would fetch stays its link: no host load, cached or not.
  const readOnly = useTranscriptReadOnly();
  if (readOnly) return <>{props.fallback}</>;
  return <HostRemoteMedia {...props} />;
}

function HostRemoteMedia({ url, alt, fallback }: { url: string; alt: string; fallback?: ReactNode }) {
  const t = useT();
  const policy = useReplyPolicy();
  const parsed = webURL(url);
  const kind = mediaKind(parsed?.pathname ?? "") ?? "video";
  const [frame, setFrame] = useState<HTMLSpanElement | null>(null);
  const near = useNearViewport(frame);
  const auto = policy.remoteImages === "always" || loadsMediaWithoutClick(url, policy);
  const { src, state, load, fail } = useMediaLoad(url, near && auto);
  const host = parsed?.host;
  const name = alt || parsed?.pathname.split("/").pop() || url;
  if (policy.remoteImages === "never") return <>{fallback}</>;
  if (src) return <MediaPlayer src={src} source={url} kind={kind} name={name} onError={fail} />;
  // A video the host fetches by itself holds the player's box while it comes (chips.css), its play
  // button already where the poster's will be, so the player takes the place it left instead of the
  // reply growing twice. Nothing in it is a control yet.
  if (kind === "video" && auto && (state === "idle" || state === "loading"))
    return (
      <span
        ref={setFrame}
        className="cv-media is-video is-remote"
        data-reserve=""
        role="img"
        aria-busy={state === "loading" || undefined}
        aria-label={name}
      >
        <span className="ui-glass cv-media__play" aria-hidden="true">
          <PlayTriangle size={20} style={{ color: "inherit" }} />
        </span>
        {host && <span className="cv-media__host">{host}</span>}
      </span>
    );
  // Waiting for a click (another site, a load the host declined) or failed: one line, like a web
  // image's placeholder, never an empty card. A failed one keeps its link (`fallback`) to open it.
  const failed = state === "failed";
  return (
    <span ref={setFrame} className={`cv-media is-${kind} is-remote`} data-failed={failed || undefined}>
      {failed && fallback ? (
        fallback
      ) : (
        <>
          <PlayTriangle size={12} className="cv-chip__icon" />
          <span className="cv-media__label">{name}</span>
        </>
      )}
      {host && <span className="cv-media__host">{host}</span>}
      {failed && <span className="cv-image-placeholder__note">{t("image.unavailable")}</span>}
      <button type="button" className="cv-image-placeholder__load" disabled={state === "loading"} onClick={load}>
        {kind === "audio" ? t("media.loadAudio") : t("media.loadVideo")}
      </button>
    </span>
  );
}

export function MediaPlayer({
  src,
  source,
  kind,
  name,
  path,
  autoPlay = false,
  onError,
}: {
  src: string;
  /** The path or link the reply named, for Open in tab (never the granted `src`). */
  source: string;
  kind: "video" | "audio";
  name: string;
  /// The file it plays: its right-click menu's Copy, Save As… and Reveal in Finder act on it.
  path?: string;
  /// Plays at once with sound and controls, as a click on its Play would (an attachment's ▶ swapped it in).
  autoPlay?: boolean;
  onError(): void;
}) {
  const t = useT();
  const [expanded, setExpanded] = useState(false);
  const media = useRef<HTMLSpanElement>(null);
  const inlineVideo = useRef<HTMLVideoElement | null>(null);
  const expandedVideo = useRef<HTMLVideoElement | null>(null);
  const expandedPlayed = useRef(false);
  const fullscreenResume = useRef<FullscreenResume | undefined>(undefined);
  // Where the inline copy's own Play continues from after the expanded player closed.
  const inlineResume = useRef<number | undefined>(undefined);
  // Closing the expanded player hands its position back, so the inline copy (paused at the
  // handoff) resumes where the expanded one stopped instead of rewinding.
  const closeExpanded = () => {
    const large = expandedVideo.current;
    const inline = inlineVideo.current;
    if (expandedPlayed.current && large && inline && large !== inline) {
      const time = large.currentTime;
      if (Number.isFinite(time)) {
        inline.currentTime = time;
        inlineResume.current = time;
      }
    }
    expandedPlayed.current = false;
    fullscreenResume.current = undefined;
    setExpanded(false);
  };
  const [short, setShort] = useState(false);
  useLayoutEffect(() => {
    if (kind !== "video") return;
    const video = media.current?.querySelector("video");
    if (!video) return;
    // Two native 37 px bars, two 8 px clearances, our 28 px target and its 4 px margin.
    // If they cannot fit, reserve an action row above the player, including before playback.
    const update = () => setShort(video.getBoundingClientRect().height < 126);
    update();
    const observer = typeof ResizeObserver === "undefined" ? undefined : new ResizeObserver(update);
    observer?.observe(video);
    return () => observer?.disconnect();
  }, [kind]);
  if (kind === "audio")
    return (
      <span className="cv-media is-audio" data-path={path}>
        {/* The name drags out as the file itself (conversation/dragOut.ts). */}
        <span className="cv-media__name" draggable={Boolean(path)}>
          {name}
        </span>
        {/* oxlint-disable-next-line jsx-a11y/media-has-caption -- an agent's recording has no captions */}
        <audio src={src} controls preload="metadata" aria-label={name} onError={onError} />
      </span>
    );
  const open = mediaOpenRequest(source);
  return (
    <span
      ref={media}
      className={`cv-media is-video${short ? " has-short-video" : ""}${expanded ? " is-expanded" : ""}`}
      data-path={path}
    >
      <VideoThumbnail
        src={src}
        name={name}
        autoPlay={autoPlay}
        onError={onError}
        onFullscreen={(resume) => {
          fullscreenResume.current = resume;
          setExpanded(true);
        }}
        videoRef={(element) => {
          inlineVideo.current = element;
        }}
        onPlay={() => {
          const time = inlineResume.current;
          inlineResume.current = undefined;
          return time;
        }}
      />
      <span className="cv-media__actions">
        {open && (
          <button
            type="button"
            className="cv-media__action"
            aria-label={t("media.openInTab")}
            title={t("media.openInTab")}
            onClick={() => void callChipHost(open.method, open.params)}
          >
            <span className="ui-glass cv-media__glass" aria-hidden="true">
              <OpenTab size={14} />
            </span>
          </button>
        )}
        <button
          type="button"
          className="cv-media__action cv-media__expand"
          aria-label={t("media.expand")}
          title={t("media.expand")}
          onClick={() => setExpanded(true)}
        >
          <span className="ui-glass cv-media__glass" aria-hidden="true">
            <Expand size={14} />
          </span>
        </button>
      </span>
      {expanded && (
        <VideoViewer
          src={src}
          name={name}
          autoPlay={fullscreenResume.current?.playing ?? false}
          onError={onError}
          onClose={closeExpanded}
          videoRef={(element) => {
            expandedVideo.current = element;
          }}
          onPlay={(element) => {
            const resume = fullscreenResume.current;
            fullscreenResume.current = undefined;
            expandedPlayed.current = true;
            inlineResume.current = undefined;
            const current = inlineVideo.current;
            if (!current || current === element) return undefined;
            const time = resume?.time ?? current.currentTime;
            // The expanded copy is the active player after an explicit Play. Keep the
            // inline copy's position, but stop it before the new copy gains sound.
            current.pause();
            return Number.isFinite(time) && time > 0 ? time : undefined;
          }}
        />
      )}
    </span>
  );
}

type FullscreenResume = { playing: boolean; time: number };

/// A video large over the pane (Expand, or an attachment's ▶ in the composer, whose tile is too small
/// for a player's controls): its name, Close (Escape) and the player. It opens paused, like the
/// thumbnail, unless `autoPlay` (the person's click on ▶ opened it to play). A click beside the
/// video closes it, as beside an image in the image viewer (ui/scrimClose.ts); a click on the video
/// or its controls does not.
export function VideoViewer({
  src,
  name,
  autoPlay = false,
  onError,
  onClose,
  onPlay,
  videoRef,
  size,
}: {
  src: string;
  name: string;
  autoPlay?: boolean;
  /// The video's own size when the host already read it (a composer attachment's `video`): the
  /// player takes its final box from its first frame, instead of WebKit's 300 × 150 until the
  /// metadata loads and then the video's size (one jump of the whole player as it opens).
  size?: { width: number; height: number };
  onError(): void;
  onClose(): void;
  onPlay?(element: HTMLVideoElement): number | undefined;
  videoRef?(element: HTMLVideoElement | null): void;
}) {
  const t = useT();
  const close = useRef<HTMLButtonElement>(null);
  // Below the pane's tab row, as the image viewer (header/tabRow.ts belowTabRowStyle).
  const below = belowTabRowStyle(useTabRow());
  const scrim = useScrimClose(onClose);
  // The player's element, for the speed, frame step and loop row under it (VideoPlayback.tsx).
  // The player re-attaches its ref on every render; only a new element is a change.
  const [element, setElement] = useState<HTMLVideoElement | null>(null);
  const callerRef = useRef(videoRef);
  useLayoutEffect(() => {
    callerRef.current = videoRef;
  });
  const forwardRef = useCallback((video: HTMLVideoElement | null) => {
    callerRef.current?.(video);
    if (video) setElement((current) => (current === video ? current : video));
  }, []);
  const videos = useCallback(() => (element ? [element] : []), [element]);
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      label={name || t("media.player")}
      className="acpmux-image-viewer"
      backdropClassName="acpmux-image-viewer-backdrop"
      style={below}
      initialFocus={close}
      onKeyDown={(event) => onPlaybackKeyDown(event, videos)}
    >
      <div className="acpmux-image-viewer-body">
        <div className="acpmux-image-viewer-bar">
          <span className="acpmux-image-viewer-title">{name}</span>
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
        {/* A click beside the video closes the viewer, as beside an image in its viewer (Leo, 2026-11-12:
            "I need to be able to, like, click outside of the video and have that exit as well"); a scrub
            dragged off the video does not (ui/scrimClose.ts). Escape and Close are its keys. */}
        {/* oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions */}
        <div
          className="cv-media-stage"
          {...scrim.props}
          {...(size && size.width > 0 && size.height > 0
            ? {
                "data-sized": "",
                style: { "--cv-media-w": size.width, "--cv-media-h": size.height } as CSSProperties,
              }
            : {})}
        >
          {/* Never autoplay on its own: only Play (or the ▶ that opened it) starts it with sound. */}
          <VideoThumbnail
            src={src}
            name={name}
            autoPlay={autoPlay}
            onError={onError}
            videoRef={forwardRef}
            onPlay={onPlay}
            bar
          />
        </div>
        <div className="cv-media-viewer__controls">
          <PlaybackBar videos={videos} transport />
        </div>
      </div>
    </Dialog>
  );
}

function useMediaPreviewAllowed(): boolean {
  const [allowed, setAllowed] = useState(() => mediaPreviewAllowed());
  useEffect(() => {
    const root = document.documentElement;
    const query = window.matchMedia?.("(prefers-reduced-motion: reduce)");
    const update = () => setAllowed(mediaPreviewAllowed(root));
    update();
    query?.addEventListener("change", update);
    const observer = typeof MutationObserver === "undefined" ? undefined : new MutationObserver(update);
    observer?.observe(root, {
      attributes: true,
      attributeFilter: ["data-agent-motion", "data-cmux-motion", "data-status-indicators"],
    });
    return () => {
      query?.removeEventListener("change", update);
      observer?.disconnect();
    };
  }, []);
  return allowed;
}

/// A video before it plays: its poster frame (the frame just after the start, read with the
/// metadata), a glass play button in its middle and its length in a corner. The pointer resting on
/// it previews it muted after the shared hover-intent dwell; a click plays it from the start with
/// sound and the player's controls. Every part a click lands on shows the arrow.
export function VideoThumbnail({
  src,
  name,
  autoPlay = false,
  onError,
  onFullscreen,
  onPlay,
  videoRef,
  bar = false,
}: {
  src: string;
  name: string;
  /// Starts playing on mount with sound and controls, as a click on its Play would.
  autoPlay?: boolean;
  /** Called after an unexpected native fullscreen transition has fully exited. */
  onFullscreen?(resume: FullscreenResume): void;
  onError(): void;
  /** Called before explicit playback starts; return a position to continue from. */
  onPlay?(element: HTMLVideoElement): number | undefined;
  videoRef?(element: HTMLVideoElement | null): void;
  /// The viewer's own row plays, scrubs and shows the clock (VideoPlayback.tsx PlaybackBar
  /// `transport`): no native bar, no hover preview, a click on the video plays or pauses it, and a
  /// play the row starts counts as the person's Play (sound, the handoff position).
  bar?: boolean;
}) {
  const t = useT();
  const video = useRef<HTMLVideoElement>(null);
  const fullscreenCallback = useRef(onFullscreen);
  const startedRef = useRef(false);
  const [started, setStarted] = useState(false);
  const [hovered, setHovered] = useState(false);
  /// The poster scrolled under a still pointer: the preview waits for the pointer to move on it.
  const parked = useRef<PointerPlace | null>(null);
  useEffect(() => trackPointerRest(), []);
  const [duration, setDuration] = useState<string | undefined>();
  /// Its metadata (and so its own size) has loaded: until then it holds the reserved box (chips.css).
  const [sized, setSized] = useState(false);
  const previewAllowed = useMediaPreviewAllowed() && !bar;
  const interceptFullscreen = Boolean(onFullscreen);
  const { shown, hover: setHover, dismiss } = useHoverIntent<boolean>({ delay: MEDIA_PREVIEW_DWELL });
  const previewing = previewAllowed && shown === true;

  useLayoutEffect(() => {
    fullscreenCallback.current = onFullscreen;
  }, [onFullscreen]);

  useEffect(() => {
    if (!interceptFullscreen) return;
    let disposed = false;
    let exitPending = false;
    let pendingResume: FullscreenResume | undefined;
    const fullscreenElement = () =>
      document.fullscreenElement ?? (document as { webkitFullscreenElement?: Element | null }).webkitFullscreenElement;
    const finishExit = () => {
      if (disposed || !exitPending || fullscreenElement()) return;
      const reveal = () => {
        if (disposed || !exitPending || fullscreenElement()) return;
        const resume = pendingResume;
        pendingResume = undefined;
        exitPending = false;
        fullscreenCallback.current?.(resume ?? { playing: false, time: 0 });
      };
      if (typeof requestAnimationFrame === "function") requestAnimationFrame(reveal);
      else reveal();
    };
    const handleExitFailure = () => {
      if (fullscreenElement()) exitPending = false;
      else finishExit();
    };
    const takeOver = () => {
      const fullscreen = fullscreenElement();
      if (!fullscreen || !video.current?.contains(fullscreen)) {
        finishExit();
        return;
      }
      if (exitPending) return;
      pendingResume = {
        playing: !video.current.paused,
        time: Number.isFinite(video.current.currentTime) ? video.current.currentTime : 0,
      };
      exitPending = true;
      video.current.pause();
      try {
        if (document.exitFullscreen) void document.exitFullscreen().then(finishExit, handleExitFailure);
        else {
          (document as { webkitExitFullscreen?: () => void }).webkitExitFullscreen?.();
          finishExit();
        }
      } catch {
        handleExitFailure();
      }
    };
    document.addEventListener("fullscreenchange", takeOver);
    document.addEventListener("webkitfullscreenchange", takeOver);
    return () => {
      disposed = true;
      exitPending = false;
      document.removeEventListener("fullscreenchange", takeOver);
      document.removeEventListener("webkitfullscreenchange", takeOver);
    };
  }, [interceptFullscreen]);

  useEffect(() => {
    if (!previewAllowed) dismiss();
  }, [dismiss, previewAllowed]);

  useEffect(() => {
    if (started || !hovered || !previewAllowed) return;
    const element = video.current;
    const cancel = () => {
      if (startedRef.current) return;
      dismiss();
      if (element?.muted) element.pause();
    };
    document.addEventListener("scroll", cancel, true);
    document.addEventListener("visibilitychange", cancel);
    window.addEventListener("pagehide", cancel);
    return () => {
      if (!startedRef.current) cancel();
      document.removeEventListener("scroll", cancel, true);
      document.removeEventListener("visibilitychange", cancel);
      window.removeEventListener("pagehide", cancel);
    };
  }, [dismiss, hovered, previewAllowed, started]);

  useEffect(() => {
    const element = video.current;
    if (!element || started) return;
    if (previewing) void element.play()?.catch(() => {});
    else if (element.muted) element.pause();
  }, [previewing, started]);

  const play = () => {
    const element = video.current;
    startedRef.current = true;
    dismiss();
    setStarted(true);
    if (!element) return;
    const handoffTime = onPlay?.(element);
    element.muted = false;
    element.currentTime = handoffTime ?? 0;
    void element.play()?.catch((error: unknown) => {
      // A player that may not start with sound (the click's activation spent on the host's
      // answer) starts muted; its controls unmute it.
      if ((error as { name?: unknown } | undefined)?.name !== "NotAllowedError") return;
      element.muted = true;
      void element.play()?.catch(() => {});
    });
  };
  // Under the viewer's row, its Play (or Space) starts the element directly: that is the person's
  // Play, so take the poster away, give it sound and continue from the handoff position.
  useEffect(() => {
    const element = video.current;
    if (!bar || !element) return;
    const started = () => {
      if (startedRef.current) return;
      startedRef.current = true;
      dismiss();
      setStarted(true);
      // The sound stays as the row's Mute set it.
      const handoffTime = onPlay?.(element);
      if (handoffTime !== undefined) element.currentTime = handoffTime;
    };
    element.addEventListener("play", started);
    return () => element.removeEventListener("play", started);
  }, [bar, dismiss, onPlay]);
  // A play that never gets data fails, as an error does: its owner says so (a sent tile: Quick Look,
  // then "Can't play here"; a reply: its name and Load), never a native spinner turning forever.
  const failRef = useRef(onError);
  useLayoutEffect(() => {
    failRef.current = onError;
  });
  useEffect(() => {
    const element = video.current;
    if (!started || !element) return;
    return watchPlaybackStall(element, () => failRef.current());
  }, [started]);
  // Mount-only: the ▶ that swapped this player in was the click.
  const autoPlayed = useRef(false);
  useEffect(() => {
    if (!autoPlay || autoPlayed.current) return;
    autoPlayed.current = true;
    play();
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- once, on mount: the ▶ that mounted it was the click
  }, []);
  return (
    <span
      className={started ? "cv-media__frame is-playing" : "cv-media__frame"}
      data-previewing={previewing ? "true" : undefined}
    >
      {/* oxlint-disable-next-line jsx-a11y/media-has-caption -- an agent's recording has no captions */}
      <video
        ref={(element) => {
          video.current = element;
          videoRef?.(element);
        }}
        src={src}
        controls={started && !bar}
        controlsList={interceptFullscreen ? "nofullscreen" : undefined}
        // Under the viewer's row nothing previews it muted: its Mute shows the sound it will play with.
        muted={!started && !bar}
        playsInline
        preload="metadata"
        aria-label={name}
        data-unsized={sized ? undefined : ""}
        onError={onError}
        onClick={
          bar && started
            ? (event) => {
                const element = event.currentTarget;
                if (element.paused) void element.play()?.catch(() => {});
                else element.pause();
              }
            : undefined
        }
        onLoadedMetadata={(event) => {
          const element = event.currentTarget;
          setSized(true);
          setDuration(formatDuration(element.duration));
          // The poster: seeking a hair past the start makes the player draw that frame (with
          // preload="metadata" it otherwise shows black until it plays).
          if (element.paused && element.currentTime === 0 && element.duration > 0.2) element.currentTime = 0.1;
        }}
      />
      {!started && (
        <button
          type="button"
          className="cv-media__poster"
          aria-label={duration ? t("media.playLength", { length: duration }) : t("media.play")}
          onClick={play}
          onMouseEnter={(event) => {
            setHovered(true);
            if (slidUnderStillPointer(event)) {
              parked.current = { x: event.clientX, y: event.clientY };
              return;
            }
            parked.current = null;
            if (previewAllowed) setHover(true, MEDIA_PREVIEW_DWELL);
          }}
          onMouseMove={(event) => {
            const still = parked.current;
            if (!still || !movedFrom(still, event)) return;
            parked.current = null;
            if (previewAllowed) setHover(true, MEDIA_PREVIEW_DWELL);
          }}
          onMouseLeave={() => {
            parked.current = null;
            setHovered(false);
            setHover(null);
          }}
        >
          <span className="ui-glass cv-media__play" aria-hidden="true">
            <PlayTriangle size={20} style={{ color: "inherit" }} />
          </span>
          {duration && (
            <span className="cv-media__duration" aria-hidden="true">
              {duration}
            </span>
          )}
        </button>
      )}
    </span>
  );
}

/// Compare, on a row of two videos (a before/after pair): both clips side by side on one clock.
export function CompareButton({ items }: { items: [CompareItem, CompareItem] }) {
  const t = useT();
  const readOnly = useTranscriptReadOnly();
  const [open, setOpen] = useState(false);
  if (readOnly) return null;
  return (
    <>
      <button type="button" className="cv-thumbs__compare" onClick={() => setOpen(true)}>
        {t("media.compare")}
      </button>
      {open && <CompareViewer items={items} onClose={() => setOpen(false)} />}
    </>
  );
}
