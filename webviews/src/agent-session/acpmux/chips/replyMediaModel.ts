import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { callChipHostWithCode } from "./host";
import { isDeniedPath, linkPath } from "./paths";
import { mediaKind } from "./mediaKind";
import type { ReplyPolicy } from "./linkStore";

export { mediaKind } from "./mediaKind";

// A GitHub user attachment exactly as the Swift rule reads it (CmuxEgress WebMedia.isAttachment,
// schemas/web-media/policy.json): an 8 to 64 character id, no query or fragment.
const ATTACHMENT = /^\/user-attachments\/assets\/[A-Za-z0-9-]{8,64}$/;
// Omit `%` from pathname so percent-encoded dot segments (`/%2e`) fall back to WHATWG `new URL()`.
const FAST_HTTPS_MEDIA_RE =
  /^https:\/\/((?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(\/[A-Za-z0-9\-._~!$&'()*+,;=:@/]*)?([?#][A-Za-z0-9\-._~!$&'()*+,;=:@/?#]*)?$/i;

export function webURL(src: string): URL | undefined {
  try {
    const url = new URL(src);
    return url.protocol === "https:" && !url.username && !url.password ? url : undefined;
  } catch {
    return undefined;
  }
}

function isWebURL(src: string): boolean {
  if (!src.includes("/.") && FAST_HTTPS_MEDIA_RE.test(src)) return true;
  return webURL(src) !== undefined;
}

/// Whether `src` is web media: an https link to a video or audio file, or a GitHub user attachment.
export function isRemoteMedia(src: string): boolean {
  if (!src.includes("/.")) {
    const fast = FAST_HTTPS_MEDIA_RE.exec(src);
    if (fast) {
      const pathname = fast[2] ?? "/";
      const attachment =
        fast[1]!.toLowerCase() === "github.com" &&
        (!fast[3] || fast[3] === "?" || fast[3] === "#" || fast[3] === "?#") &&
        ATTACHMENT.test(pathname);
      return attachment || mediaKind(pathname) !== undefined;
    }
  }
  const url = webURL(src);
  if (!url) return false;
  const attachment =
    url.hostname === "github.com" && !url.port && !url.search && !url.hash && ATTACHMENT.test(url.pathname);
  return attachment || mediaKind(url.pathname) !== undefined;
}

/// Whether web media at `src` loads without a click under `click`: it starts with one of the
/// prefixes the host named (`clickFreeMediaSources`). The host makes its own, stricter test on the
/// same string (AgentPaneSafeFetch.clickFreeMediaHops) and declines a load it does not pass, which
/// the page then shows as Load, never as a failure.
export function loadsMediaWithoutClick(src: string, policy: ReplyPolicy): boolean {
  const sources = policy.clickFreeMediaSources;
  if (policy.remoteImages !== "click" || !Array.isArray(sources) || !isRemoteMedia(src)) return false;
  return sources.some(
    (prefix) => typeof prefix === "string" && prefix.startsWith("https://") && src.startsWith(prefix),
  );
}

/// The host request that opens `source` in a tab, as a link to it would open: a web video
/// (https only) in a cmux browser tab (`browser.openIn` with `cmux`), a file through the path
/// chip's `link.openPath` (cmux's file pages, which play video and run nothing). The host checks
/// either again and places the tab by the link setting. Nil for anything else.
export function mediaOpenRequest(source: string): { method: string; params: Record<string, string> } | undefined {
  if (isWebURL(source)) return { method: "browser.openIn", params: { url: source, browserId: "cmux" } };
  // A path or a local `file://` URL; any other scheme (and a file URL on another host) opens nothing.
  const path = linkPath(source);
  if (!path || isDeniedPath(path)) return undefined;
  return { method: "link.openPath", params: { path } };
}

/// A video's length as the thumbnail shows it: `m:ss`, or `h:mm:ss` from an hour. Nil when the
/// length is unknown (a live stream, metadata not read yet).
export function formatDuration(seconds: number): string | undefined {
  if (!Number.isFinite(seconds) || seconds <= 0) return undefined;
  const total = Math.max(1, Math.round(seconds));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = String(total % 60).padStart(2, "0");
  return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${s}` : `${m}:${s}`;
}

/// The URL the pane plays `source` (a path, a `file://` URL or a web link) by, as the host grants it
/// (`media.load`): a `__media/` URL on the page's own origin that the host serves in byte
/// ranges, so a file of any size streams and is never read whole. Nil when the host refuses it.
/// A local path is asked on every mount, never cached across them: it names a different file in
/// another chat (a remote one names its own machine's), and only the host knows which chat the pane
/// shows now. The host hands the same file the same URL, so asking again costs one round trip. A web
/// link names the same media in every chat, so its copy is kept (`webGranted`).
/// `auto`: a web load the page starts without a click (a click-free source, or `images.remote =
/// always`); the host then spends no click the person made for something else, and declines a
/// source it does not load by itself.
export async function loadPlayableMedia(source: string, auto = false): Promise<string | undefined> {
  return (await loadPlayableMediaOutcome(source, auto)).src;
}

/// Host refusals of a load with no click that a click gets past: not a click-free source after all,
/// or larger than a load with no click may fetch. Anything else (gone, refused, not a video) failed.
const NEEDS_CLICK = new Set(["link.gesture_required", "link.image_too_large"]);

/// ``loadPlayableMedia``, and whether a load with no click was only declined (`NEEDS_CLICK`): the
/// page then waits for Load and does not say the media is unavailable.
export async function loadPlayableMediaOutcome(
  source: string,
  auto = false,
): Promise<{ src?: string; declined?: boolean }> {
  const web = isWebURL(source);
  const known = web ? webGranted.get(source) : undefined;
  if (known) {
    if (!auto) autoWebGranted.delete(source);
    else touchWebGranted(source);
    return { src: known };
  }
  const asked = web && auto;
  const { reply, code } = await callChipHostWithCode(
    "media.load",
    asked ? { src: source, auto: true } : { src: source },
  );
  const url = (reply as { src?: unknown } | undefined)?.src;
  // The gallery's fixture answers a data URL; the page's CSP plays only its own media URLs, on the
  // pane's own host or the shared page host (`cmux-page://cmux.agent/__media/`).
  if (typeof url !== "string" || !GRANTED_MEDIA.test(url))
    return { declined: asked && code !== undefined && NEEDS_CLICK.has(code) };
  if (web) rememberWebGranted(source, url, auto);
  return { src: url };
}

/// A URL the host grants: a `__media/` path on one of the agent page's two origins, or the gallery's data URL.
const GRANTED_MEDIA = /^(cmux-agent:\/\/pane\/__media\/|cmux-page:\/\/cmux\.agent\/__media\/|data:(video|audio)\/)/;

/// Most auto-loaded (click-free) web media URLs kept across remounts in O(1) LRU order.
/// Click-loaded grants are kept so a user never has to click Load a second time on remount.
export const MAX_WEB_GRANTED_MEDIA = 128;

/// The host's copy of each web link already fetched, so a remount plays it without Load again.
export const webGranted = new Map<string, string>();
/// Auto-loaded (click-free, re-fetchable) entries in LRU order (oldest first).
const autoWebGranted = new Set<string>();

function rememberWebGranted(source: string, url: string, auto: boolean): void {
  webGranted.set(source, url);
  autoWebGranted.delete(source);
  if (!auto) return;
  autoWebGranted.add(source);
  while (autoWebGranted.size > MAX_WEB_GRANTED_MEDIA) {
    const oldest = autoWebGranted.values().next().value!;
    autoWebGranted.delete(oldest);
    webGranted.delete(oldest);
  }
}

/// Refreshes LRU recency when a mounted media tile reuses a cached auto-loaded grant.
export function touchWebGranted(source: string): void {
  if (!autoWebGranted.has(source)) return;
  if (!webGranted.has(source)) {
    autoWebGranted.delete(source);
    return;
  }
  autoWebGranted.delete(source);
  autoWebGranted.add(source);
}

/// Drops a granted web media entry when playback fails or is invalidated.
export function forgetWebGranted(source: string): void {
  autoWebGranted.delete(source);
  webGranted.delete(source);
}

export function resetWebGrantedForTest(): void {
  autoWebGranted.clear();
  webGranted.clear();
}

/// How long a player may wait for data with nothing to show before it counts as failed: the native
/// player's spinner never turns forever over a file that never streams (a granted URL whose ranges
/// never come, a codec it reads the header of and then stalls on; Leo, 2026-11-22: two tiles that
/// only spun under "What is this situation man with these attachments!?").
export const PLAYBACK_STALL_MS = 15_000;

/// Watches `video`, asked to play, for a wait that never ends: from now, and from every `waiting` or
/// `stalled` after, it must reach data it can play (`canplay`, `playing`) within `ms`, or `onStall`
/// runs once. A pause (the person's) or the player leaving stops the clock; a play starts it again.
/// O(1) per media event; one timer at most. Returns the stop.
const STALL_WAIT_EVENTS = ["waiting", "stalled", "play"] as const;
const STALL_CLEAR_EVENTS = ["canplay", "canplaythrough", "playing", "pause", "ended"] as const;

export function watchPlaybackStall(video: HTMLMediaElement, onStall: () => void, ms = PLAYBACK_STALL_MS): () => void {
  const doc = video.ownerDocument;
  const view = doc.defaultView;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let stalled = false;
  let stopped = false;
  const clear = () => {
    if (timer !== undefined) clearTimeout(timer);
    timer = undefined;
  };
  const arm = () => {
    clear();
    if (stopped || stalled || video.paused || isPageHidden(doc)) return;
    // timeout: one bounded wait for data; cleared by data, a pause, a parked tab or the player leaving.
    timer = (view ?? globalThis).setTimeout(() => {
      timer = undefined;
      if (stopped || stalled || video.paused || video.readyState >= 3 || isPageHidden(doc)) return;
      stalled = true;
      onStall();
    }, ms);
  };
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (stopped) return;
    if (hidden) clear();
    else if (!stalled && !video.paused && video.readyState < 3) arm();
  }, doc);
  for (let i = 0; i < STALL_WAIT_EVENTS.length; i += 1) video.addEventListener(STALL_WAIT_EVENTS[i]!, arm);
  for (let i = 0; i < STALL_CLEAR_EVENTS.length; i += 1) video.addEventListener(STALL_CLEAR_EVENTS[i]!, clear);
  if (!video.paused && video.readyState < 3) arm();
  return () => {
    stopped = true;
    clear();
    stopVisibility();
    for (let i = 0; i < STALL_WAIT_EVENTS.length; i += 1) video.removeEventListener(STALL_WAIT_EVENTS[i]!, arm);
    for (let i = 0; i < STALL_CLEAR_EVENTS.length; i += 1) video.removeEventListener(STALL_CLEAR_EVENTS[i]!, clear);
  };
}
