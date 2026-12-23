// Where a reply's image comes from and whether it shows, for the image (ReplyImage.tsx) and for the rows the
// app's Metal transcript draws (metalRows/md/pictures.ts).
import type { PathInfo, ReplyPolicy } from "./linkStore";
import { isDeniedPath, isTemplatePath, pathName } from "./paths";
import { localImageSource, remoteImageHost } from "./replyImageModel";
import { isRemoteMedia, mediaKind } from "./replyMediaModel";

export type ReplyImageSource =
  /// Plain words: a template's (`${variant}-320.png`), or a denied file of another machine.
  | { is: "words"; text: string }
  | { is: "elsewhere"; path: string }
  /// Not an image the pane shows: its name as a link or text.
  | { is: "fallback" }
  | { is: "media" | "file"; path: string }
  | { is: "webMedia" }
  | { is: "web"; host: string };

/// `away`: the files it names are another machine's (an agent's message from there, or a read-only reader).
export function replyImageSource(src: string, alt: string, away: boolean, readOnly: boolean): ReplyImageSource {
  // A template or placeholder names no file: its text, never a chip.
  if (isTemplatePath(src)) return { is: "words", text: alt || pathName(src.split(/[?#]/)[0]!) };
  const path = localImageSource(src);
  // Another machine's image: its chip, never a file of the same path here; a denied one is its name.
  if (path && away)
    return isDeniedPath(path) ? { is: "words", text: alt || pathName(path) } : { is: "elsewhere", path };
  // Read only, a web image or media file stays its link text: nothing asks the owner's host.
  if (readOnly) return { is: "fallback" };
  if (path) return { is: mediaKind(path) ? "media" : "file", path };
  if (isRemoteMedia(src)) return { is: "webMedia" };
  const host = remoteImageHost(src);
  return host ? { is: "web", host } : { is: "fallback" };
}

/// A local image by the host's answer about its file. It refuses a file outside the folders unless outside files
/// open without asking (`outsideRoots: open`), so the page asks only for one it may show.
export function localImageLook(path: string, info: PathInfo | undefined, answered: boolean, policy: ReplyPolicy) {
  const place = info?.place;
  const denied = place === "denied" || isDeniedPath(path);
  const missing = place === "missing";
  const outsideLoads = policy.outsideRoots === "open";
  return {
    denied,
    missing,
    outside: place === "outside",
    outsideLoads,
    loadable: answered && !denied && (place !== "outside" || outsideLoads) && !missing,
    /// The file has an Open where its image does not show.
    canOpen: place === "outside" ? policy.outsideRoots !== "text" : !missing,
  };
}
