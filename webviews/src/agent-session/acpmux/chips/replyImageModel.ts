import { DataUrlCache, IMAGE_CACHE_MAX_CHARS, IMAGE_CACHE_MAX_ENTRIES } from "./imageCache";
import { type ReplyPolicy } from "./linkStore";
import { isTemplatePath, linkPath } from "./paths";

const SCHEME_PREFIX_RE = /^[A-Za-z][A-Za-z0-9+.-]*:/;

/// A local image: an absolute path, a `file://` URL or a relative path (from the session's folder).
export function localImageSource(src: string): string | undefined {
  if (isTemplatePath(src)) return undefined;
  const path = linkPath(src);
  if (path) return path;
  if (SCHEME_PREFIX_RE.test(src) || src.startsWith("//") || src.startsWith("#") || src.startsWith("?"))
    return undefined;
  const q = src.indexOf("?");
  const h = src.indexOf("#");
  const cut = q < 0 ? h : h < 0 ? q : Math.min(q, h);
  const head = cut < 0 ? src : src.slice(0, cut);
  return head || undefined;
}

const FAST_HTTPS_HOST_RE =
  /^https:\/\/((?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?:[/?#]|$)/i;

/// The https image's site, or undefined for anything else.
export function remoteImageHost(src: string): string | undefined {
  const fast = FAST_HTTPS_HOST_RE.exec(src);
  if (fast) return fast[1]!.toLowerCase();
  try {
    const url = new URL(src);
    return url.protocol === "https:" && !url.username && !url.password ? url.host : undefined;
  } catch {
    return undefined;
  }
}

/// Whether the web image at `src` loads without a click under `click`: it is written exactly
/// `https://<a host the host named>/…` (lowercase, no port, user info, backslash or space before
/// the path), the same test the host makes on the same string, so the two never disagree.
export function loadsWithoutClick(src: string, policy: ReplyPolicy): boolean {
  if (policy.remoteImages !== "click" || !Array.isArray(policy.clickFreeImageHosts)) return false;
  if (!src.startsWith("https://")) return false;
  const hosts = policy.clickFreeImageHosts;
  for (let i = 0; i < hosts.length; i += 1) {
    const host = hosts[i];
    if (typeof host === "string" && src.startsWith(host, 8) && src.charCodeAt(8 + host.length) === 47) return true;
  }
  return false;
}

/// Sources an automatic load started for, so a render twice in a row asks the host once.
export const started = new Set<string>();
/// Sources the host declined to load without a click (`image.load` with `auto: true` answered no
/// image): they wait for a click, so an opening chat does not wait on them (unsettledHeights.ts).
/// Apart from `started`, which an automatic load sets during the render that asks, before its state
/// says loading.
export const declined = new Set<string>();
/// Images that loaded on their own (a file in the folders, a web image under "always"), the most
/// recently drawn first. One it forgets loads again on its own when it draws.
export const HIDDEN_IMAGE_CACHE_MAX_ENTRIES = 8;
export const HIDDEN_IMAGE_CACHE_MAX_CHARS = 2_000_000;
export const loaded = new DataUrlCache(IMAGE_CACHE_MAX_ENTRIES, IMAGE_CACHE_MAX_CHARS, (src) => started.delete(src));

/// Trims auto-reloaded reply image data URLs when the page hides (keeps recent viewport thumbnails warm;
/// never evicts `clicked`, which would require another user gesture to reload).
export function trimReplyImageCacheForHidden(
  maxEntries = HIDDEN_IMAGE_CACHE_MAX_ENTRIES,
  maxChars = HIDDEN_IMAGE_CACHE_MAX_CHARS,
): number {
  return loaded.trimTo(maxEntries, maxChars);
}
/// Images the reader loaded with "Load image". They stay: loading one again would need another
/// click (the host spends a gesture on each), so forgetting it would leave its placeholder.
export const clicked = new Map<string, string>();

/// The data URL a local or web image already loaded to, if it has (the image viewer steps to it).
export const loadedImageSrc = (src: string): string | undefined => clicked.get(src) ?? loaded.get(src);

/// Instances waiting on a load another instance of the same source started (the transcript's tile and
/// the Gallery's, say): they hear when it ends, since `started` keeps them from asking the host again.
/// Kept here with `started`, so a hot swap of ReplyImage.tsx keeps the waiters an in-flight load wakes.
export const waiting = new Map<string, Set<() => void>>();
export const loadEnded = (src: string) => {
  // Waiters stay until they unmount or show the image: one that wakes to a failed load may find
  // another instance already retrying, and must hear that retry end too.
  waiting.get(src)?.forEach((wake) => wake());
};
