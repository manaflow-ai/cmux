// Images in replies that are not data URLs (decision D5). The page loads no image itself (CSP
// `img-src data:`, `connect-src 'none'`); the host reads or fetches it (`image.load`) and answers
// a data URL. A file inside the session's folders loads at once; a web image follows
// `agentPane.images.remote`: a placeholder with its site and "Load image" (click, the default),
// its link only (never), or at once (always). Under click, an image from a site the host names
// click-free (raw.githubusercontent.com: PR screenshots) loads at once too (`loadsWithoutClick`);
// if the host refuses that load, its Load image shows. Every web load uses the host's network
// rules, and the host checks the site again.
// A local image the host will not show (outside the local image roots, missing, or a failed load)
// draws as a compact card: its alt text, its file name and Open, the path chip's open with the
// same outside-root confirmation. A deny-listed path is its alt text only. An image outside the
// session's folders loads at once too when `agentPane.links.outsideRoots` is `open` (the default),
// the setting under which its chip opens without asking: a preview needs no click (Leo,
// 2026-10-31: "I SHOULDN'T EVEN HAVE TO CLICK THE OPEN BUTTON IT SHOULD JUST PREVIEW"). A file
// that is not there has no Open, and a template path (`${variant}-320.png`) is plain text.
// A reply's own images (`thumb`) wait in a glass thumbnail of a fixed shape (waiting, Load image,
// unavailable, and a shown one until it loads); a loaded one is the whole image in its own shape
// (chips.css .cv-thumb--sized), and a click opens it in the image viewer.
import { useContext, useEffect, useState, type CSSProperties, type ReactNode } from "react";
import { useT } from "../i18n";
import { ImageIcon, Lock } from "../conversation/icons";
import { knownImageSize, rememberImageSize } from "../conversation/imageEntries";
import { useUnsettledHeight } from "../conversation/unsettledHeights";
import { useViewportReach } from "../useNearViewport";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import { callChipHost, callChipHostResult } from "./host";

import { ElsewhereChip } from "./LinkChips";
import { useMessageScope } from "./messageScope";
import { usePathInfo, useReplyPolicy } from "./linkStore";
import { RemoteMedia, ReplyMedia } from "./ReplyMedia";
import { mediaKind } from "./replyMediaModel";
import { isRemoteMedia } from "./replyMediaModel";
import { isDeniedPath, isTemplatePath, pathName } from "./paths";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import {
  localImageSource,
  remoteImageHost,
  loadsWithoutClick,
  started,
  declined,
  loaded,
  clicked,
  waiting,
  loadEnded,
  unavailableReason,
  NOTE_KEY,
} from "./replyImageModel";

/// `code`: why the host did not load it (its error code), when it said.
type State =
  | { kind: "idle" }
  | { kind: "loading" }
  | { kind: "shown"; src: string }
  | { kind: "failed"; code?: string };

/// `auto`: load without a click. `clickFree`: that load is one the host may refuse (the image is
/// not one it calls click-free after all); the page tells it so (`auto: true`), so a refusal spends
/// no gesture, and the image then waits for its Load image instead of drawing as unavailable.
function useImageLoad(src: string, auto: boolean, clickFree = false) {
  const [state, setState] = useState<State>(() => {
    const known = clicked.get(src) ?? loaded.get(src);
    return known ? { kind: "shown", src: known } : { kind: "idle" };
  });
  const load = (byClick: boolean) => {
    setState({ kind: "loading" });
    const asked = !byClick && clickFree;
    void callChipHostResult("image.load", asked ? { src, auto: true } : { src }).then(({ value: reply, code }) => {
      const data = (reply as { src?: unknown } | undefined)?.src;
      if (typeof data === "string" && data.startsWith("data:image/")) {
        declined.delete(src);
        if (byClick) clicked.set(src, data);
        else loaded.set(src, data);
        setState({ kind: "shown", src: data });
      } else if (asked) {
        // `started` keeps it, so it is not asked again by itself; a click loads it as any other.
        declined.add(src);
        setState({ kind: "idle" });
      } else {
        started.delete(src);
        setState({ kind: "failed", code });
      }
      loadEnded(src);
    });
  };
  // An instance whose source another one is loading shows what it loaded; if that load failed, this
  // one asks the host itself (the render below, as `started` is cleared).
  const waits = auto && state.kind === "idle" && started.has(src);
  useEffect(() => {
    if (!waits) return;
    const wake = () => {
      const known = clicked.get(src) ?? loaded.get(src);
      setState(known ? { kind: "shown", src: known } : { kind: "idle" });
    };
    // The load may have ended before this effect ran (a fast host answers before the commit): hear it now.
    if (clicked.has(src) || loaded.get(src) !== undefined || !started.has(src)) return wake();
    const set = waiting.get(src) ?? new Set<() => void>();
    waiting.set(src, set.add(wake));
    return () => {
      set.delete(wake);
      if (!set.size && waiting.get(src) === set) waiting.delete(src);
    };
  }, [waits, src]);
  if (auto && state.kind === "idle" && !started.has(src)) {
    started.add(src);
    queueMicrotask(() => load(false));
  }
  return { state, load: () => load(true) };
}

/// A shown image: a click opens it in the image viewer where the pane has one. `path` is the file
/// a reply named for it, so the viewer's Show in Finder selects that file.
export function OpenableImage({
  src,
  alt,
  path,
  thumb = false,
}: {
  src: string;
  alt: string;
  path?: string;
  thumb?: boolean;
}) {
  const t = useT();
  const openImage = useContext(ImageViewerContext);
  // A thumbnail's frame takes the drawn image's own shape (chips.css .cv-thumb--sized), so a phone shot
  // is a narrow column, not a centred column in a wide box: from its first paint when its size is known
  // (its data URL's header, or the size it drew at before), else once it loads. Until then it keeps the
  // fixed frame, so a slow image holds its place.
  // A reply image (not a thumbnail) takes its box from its width and height attributes, known the
  // same way, so it too is drawn at its own height before it decodes.
  const [natural, setNatural] = useState(() => knownImageSize(src));
  // A thumbnail whose size is not known yet, or a reply image (its height is the image's) not loaded
  // yet, takes another height once it loads: an opening chat waits for it (unsettledHeights.ts).
  // A lazy image a screen or more away (or in a hidden pane) loads only once the reader comes near it,
  // so nothing waits on it then.
  const [ended, setEnded] = useState(false);
  const [element, setElement] = useState<HTMLImageElement | null>(null);
  const reach = useViewportReach(element);
  useUnsettledHeight(!ended && !natural && reach !== "far");
  const image = (
    <img
      ref={setElement}
      className={thumb ? "cv-thumb__img" : "cv-img"}
      src={src}
      width={!thumb ? natural?.width : undefined}
      height={!thumb ? natural?.height : undefined}
      alt={alt}
      loading="lazy"
      onLoad={(event) => {
        setEnded(true);
        const { naturalWidth: width, naturalHeight: height } = event.currentTarget;
        if (!(width > 0 && height > 0)) return;
        rememberImageSize({ src }, { width, height });
        setNatural((known) => (known?.width === width && known.height === height ? known : { width, height }));
      }}
      onError={() => setEnded(true)}
      // Decode the host-backed source as part of this paint so the final pixels do not arrive in a
      // second, visibly different frame.
      decoding="sync"
    />
  );
  const thumbClass = natural ? "cv-thumb cv-thumb--sized" : "cv-thumb";
  const shape = natural ? ({ "--thumb-w": natural.width, "--thumb-h": natural.height } as CSSProperties) : undefined;
  if (!openImage)
    return thumb ? (
      <span className={thumbClass} style={shape}>
        {image}
      </span>
    ) : (
      image
    );
  return (
    <button
      type="button"
      className={thumb ? thumbClass : "cv-img-open"}
      data-open-image
      /* The file a reply read the image from: the context menu's Show in Finder selects it. */
      data-image-path={path || undefined}
      /* A button is not draggable by default: the image drags out as a file (conversation/dragOut.ts). */
      draggable
      title={alt || t("image.view")}
      style={thumb ? shape : undefined}
      onClick={() => openImage(src, alt, path)}
    >
      {image}
    </button>
  );
}

/// The thumbnail's box while its image is not shown: the same shape as the shown image.
function ThumbFrame({ state, children }: { state: "waiting" | "placeholder"; children?: ReactNode }) {
  return <span className={`cv-thumb is-${state}`}>{children}</span>;
}

/// `fallback` is how the image draws when the pane will not show it (its name as a link or text).
/// `thumb`: draw in the reply's fixed-shape thumbnail (Markdown.tsx), in every state.
/// `hideMissing`: a file that is not there draws nothing (a tool's strip, whose paths are read from
/// its output and may name a file it never wrote).
export function ReplyImage({
  src,
  alt,
  fallback,
  thumb = false,
  hideMissing = false,
}: {
  src: string;
  alt: string;
  fallback: ReactNode;
  thumb?: boolean;
  hideMissing?: boolean;
}) {
  const scope = useMessageScope();
  const readOnly = useTranscriptReadOnly();
  // A template or placeholder (`${variant}-320.png`) names no file: its text, never a chip.
  if (isTemplatePath(src)) return <span className="cv-chip-plain">{alt || pathName(src.split(/[?#]/)[0]!)}</span>;
  const local = localImageSource(src);
  // Another machine's image (or, read only, the owner's): its chip, never a file of the same path
  // here; a denied one is its name.
  if (local && (scope?.host !== undefined || readOnly))
    return isDeniedPath(local) ? (
      <span className="cv-chip-plain">{alt || pathName(local)}</span>
    ) : (
      <ElsewhereChip path={local} host={scope?.host ?? ""} label={alt || undefined} />
    );
  // Read only, a web image or media file stays its link text: nothing asks the owner's host.
  if (readOnly) return <>{fallback}</>;
  if (local && mediaKind(local)) return <ReplyMedia path={local} alt={alt} fallback={fallback} />;
  if (!local && isRemoteMedia(src)) return <RemoteMedia url={src} alt={alt} fallback={fallback} />;
  const host = local ? undefined : remoteImageHost(src);
  if (!local && !host) return <>{fallback}</>;
  return local ? (
    <LocalImage src={src} path={local} alt={alt} fallback={fallback} thumb={thumb} hideMissing={hideMissing} />
  ) : (
    <RemoteImage src={src} alt={alt} host={host!} fallback={fallback} thumb={thumb} />
  );
}

function LocalImage({
  src,
  path,
  alt,
  fallback,
  thumb,
  hideMissing,
}: {
  src: string;
  path: string;
  alt: string;
  fallback: ReactNode;
  thumb: boolean;
  hideMissing: boolean;
}) {
  const t = useT();
  const { info, answered, policy } = usePathInfo(path);
  const place = info?.place;
  const denied = place === "denied" || isDeniedPath(path);
  // The host refuses a file outside the folders unless outside files open without asking
  // (`outsideRoots: open`), so the page asks only for one it may show.
  const outsideLoads = policy.outsideRoots === "open";
  const loadable = answered && !denied && (place !== "outside" || outsideLoads) && place !== "missing";
  const { state } = useImageLoad(src, loadable);
  // Waiting on the host (its answer about the file, then the file itself), the image draws in a
  // frame of another shape than its own: an opening chat waits for it (unsettledHeights.ts).
  useUnsettledHeight(!denied && (!answered || (loadable && (state.kind === "idle" || state.kind === "loading"))));
  if (state.kind === "shown") return <OpenableImage src={state.src} alt={alt} path={path} thumb={thumb} />;
  if (denied) return <span className="cv-chip-plain">{alt || pathName(path)}</span>;
  if (place === "missing" && hideMissing) return null;
  // Outside and loading (or about to): the same waiting frame as a file in the folders.
  const outside = place === "outside" && !(outsideLoads && state.kind !== "failed");
  if (!outside && place !== "missing" && state.kind !== "failed")
    return thumb ? (
      <ThumbFrame state="waiting">
        <ImageIcon size={20} className="cv-chip__icon" />
        <span className="cv-thumb__name">{alt || pathName(path)}</span>
      </ThumbFrame>
    ) : (
      <>{fallback}</>
    );
  const why = unavailableReason(place, state.kind === "failed" ? state.code : undefined);
  const canOpen = outside ? policy.outsideRoots !== "text" : why !== "missing" && why !== "elsewhere";
  const note = t(NOTE_KEY[why]);
  const card = (
    <span
      className={`cv-image-file${outside ? " is-outside" : ""}`}
      data-path={path}
      data-why={outside ? undefined : why}
    >
      <ImageIcon size={16} className="cv-chip__icon" />
      {alt && <span className="cv-image-file__alt">{alt}</span>}
      <span className="cv-image-file__name">{pathName(path)}</span>
      {outside && <Lock size={12} className="cv-chip__lock" />}
      {!outside && <span className="cv-image-file__note">{note}</span>}
      {canOpen && (
        <button
          type="button"
          className="cv-image-file__open"
          onClick={() => void callChipHost("link.openPath", { path })}
        >
          {t("image.open")}
        </button>
      )}
    </span>
  );
  return thumb ? <ThumbFrame state="placeholder">{card}</ThumbFrame> : card;
}

function RemoteImage({
  src,
  alt,
  host,
  fallback,
  thumb,
}: {
  src: string;
  alt: string;
  host: string;
  fallback: ReactNode;
  thumb: boolean;
}) {
  const t = useT();
  const policy = useReplyPolicy();
  const clickFree = loadsWithoutClick(src, policy);
  const auto = policy.remoteImages === "always" || clickFree;
  const { state, load } = useImageLoad(src, auto, clickFree);
  // A web image that loads by itself is on its way: an opening chat waits for it, as for a file.
  // One the host declined to load without a click waits for its click: nothing waits on it.
  useUnsettledHeight(auto && (state.kind === "loading" || (state.kind === "idle" && !declined.has(src))));
  if (state.kind === "shown") return <OpenableImage src={state.src} alt={alt} thumb={thumb} />;
  if (policy.remoteImages === "never") return <>{fallback}</>;
  const placeholder = (
    <span className="cv-image-placeholder">
      <ImageIcon size={16} className="cv-chip__icon" />
      <span className="cv-image-placeholder__host">{host}</span>
      {state.kind === "failed" ? (
        <span className="cv-image-placeholder__note">{t(NOTE_KEY[unavailableReason(undefined, state.code)])}</span>
      ) : (
        <button type="button" className="cv-image-placeholder__load" disabled={state.kind === "loading"} onClick={load}>
          {t("image.load")}
        </button>
      )}
    </span>
  );
  return thumb ? <ThumbFrame state="placeholder">{placeholder}</ThumbFrame> : placeholder;
}
