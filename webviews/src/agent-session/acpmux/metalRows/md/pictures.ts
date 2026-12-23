// A reply's pictures and clips as the app shows them: which one it is and whether it shows, by the same
// functions as the page's own (chips/ReplyImage.tsx, chips/ReplyMedia.tsx). The app loads the bytes.
import { replyPolicy } from "../../chips/linkStore";
import { knownImageSize } from "../../conversation/imageEntries";
import { imageLabelOptions, inlineImageLook } from "../../conversation/inlineImageLook";
import type { ThumbItem } from "../../conversation/inlineMedia";
import { isStillVisual } from "../../conversation/toolVisualPreviewModel";
import { linkLabel, renderInline, type InlineOptions } from "../../conversation/inlineMarkdown";
import { pathName } from "../../chips/paths";
import { loadedImageSrc, loadsWithoutClick } from "../../chips/replyImageModel";
import { localImageLook, replyImageSource } from "../../chips/replyImageLook";
import { loadsMediaWithoutClick, mediaKind, webURL } from "../../chips/replyMediaModel";
import { ElsewhereChip, ForeignFileRef } from "../../chips/LinkChips";
import { createElement } from "react";
import { heldId } from "../pictures";
import { hostPath, isAway } from "./chips";
import type { MetalPicture, MetalSpan } from "./schema";
import { chipOf, spansOf, wordsOf, type At } from "./spans";

const IMAGE = "site.permission.images";

/** `![alt](src)` as a picture, or the words and chips drawn in its place. */
export function pictureOf(source: string, opts: InlineOptions, at: At): MetalPicture | MetalSpan[] {
  const { t } = at.reading.env;
  const look = inlineImageLook(source, opts);
  if (look.is === "data") return { src: look.src, alt: look.alt, ...sizeOf(look.src) };
  if (look.is === "foreign") return spansOf(createElement(ForeignFileRef, { id: look.id }), at);
  if (look.is === "oversized") {
    const said = look.alt
      ? renderInline(look.alt, { ...imageLabelOptions(opts), started: opts.started })
      : t("markdown.imageTooLarge");
    return [chipOf(said, at, { chip: "image", icon: IMAGE, title: t("markdown.imageTooLarge") })];
  }
  const { src, alt, name, href } = look;
  return pictureFrom(src, alt, at, () => [
    chipOf(linkLabel(name, imageLabelOptions(opts)), at, { chip: "image", icon: IMAGE, ...(href && { href }) }),
  ]);
}

/** The picture `src` as the host and the settings let it show, or what is drawn in its place: `asLink` where the pane shows
 * none. `hideMissing`: a file that is not there is nothing. */
export function pictureFrom(
  src: string,
  alt: string,
  at: At,
  asLink: () => MetalSpan[],
  hideMissing = false,
): MetalPicture | MetalSpan[] {
  const { t } = at.reading.env;
  const { env, place } = at.reading;
  const from = replyImageSource(src, alt, isAway(at), env.readOnly);
  if (from.is === "words") return spansOf(from.text, at);
  if (from.is === "elsewhere")
    return spansOf(
      createElement(ElsewhereChip, { path: from.path, host: place.host ?? "", label: alt || undefined }),
      at,
    );
  if (from.is === "fallback") return asLink();
  if (from.is === "media" || from.is === "file") {
    const { path } = from;
    const { info, answered, policy } = hostPath(path, at);
    const file = localImageLook(path, info, answered, policy);
    const kind = from.is === "media" ? mediaKind(path) : undefined;
    const known: MetalPicture = { src, alt, path, ...(kind && { kind }) };
    const called = alt || pathName(path);
    if (file.denied) return spansOf(called, at);
    if (file.missing && hideMissing) return [];
    if (!answered) return { ...known, as: "wait", name: called };
    // A clip outside the folders never plays in the reply; an image does when outside files open by themselves.
    if (file.loadable && !(kind && file.outside)) return { ...known, ...sizeOf(loadedImageSrc(src)) };
    return {
      ...known,
      as: "card",
      name: pathName(path),
      ...(!file.outside && { after: t("image.unavailable") }),
      ...(file.canOpen && { word: t("image.open"), press: `path::${path}` }),
    };
  }
  const policy = replyPolicy();
  at.reading.answer(() => replyPolicy().remoteImages);
  if (policy.remoteImages === "never") return asLink();
  if (from.is === "web") {
    const loads = policy.remoteImages === "always" || loadsWithoutClick(src, policy);
    return {
      src,
      alt,
      ...(loads ? sizeOf(loadedImageSrc(src)) : { as: "load", name: from.host, word: t("image.load") }),
    };
  }
  const url = webURL(src);
  const kind = mediaKind(url?.pathname ?? "") ?? "video";
  if (policy.remoteImages === "always" || loadsMediaWithoutClick(src, policy)) return { src, alt, kind };
  return {
    src,
    alt,
    kind,
    as: "load",
    name: alt || url?.pathname.split("/").pop() || src,
    ...(url && { after: url.host }),
    word: t(kind === "audio" ? "media.loadAudio" : "media.loadVideo"),
  };
}

/** A picture's size, once the page has had it. */
function sizeOf(src: string | undefined): { w?: number; h?: number } {
  const size = src === undefined ? undefined : knownImageSize(src);
  return size ? { w: size.width, h: size.height } : {};
}

/** A row of thumbnails: each one's caption is its written label, or in a row of several its alt text. */
export function picturesOf(items: readonly ThumbItem[], opts: InlineOptions, at: At): MetalPicture[] {
  return items.map((item) => {
    const read = pictureOf(`![${item.alt}](${item.src})`, opts, at);
    const cap = item.label ?? (items.length > 1 ? item.alt : "");
    // One that does not show stands in the row as its words.
    const pic = Array.isArray(read) ? worded(item.src, item.alt, read, at) : read;
    return cap ? { ...pic, cap } : pic;
  });
}

const worded = (src: string, alt: string, words: MetalSpan[], at: At): MetalPicture => ({
  src,
  alt,
  as: "card",
  name: words.map((span) => wordsOf(typeof span === "string" ? span : span.t, at)).join(""),
});

/** The pictures a call returned or wrote, `alt` their words (conversation/ToolRow.tsx `ToolImages`). */
export type ShotsPart = { type: "shots"; sources: readonly string[]; alt: string; small?: true };

/** What a line's pictures are read as: its words are another's. */
export const shotsOf = (line: string) => `${line}|shots`;

/** What the line `id` shows of its call's pictures: each of them once it is `open`, else the first still one, small at its end
 * (ToolVisualPreview.tsx), its words the line's `label`. */
export function shotsUnder(id: string, sources: readonly string[], label: string, open: boolean) {
  const still = open ? undefined : sources.find(isStillVisual);
  const part: ShotsPart = open
    ? { type: "shots", sources, alt: "" }
    : { type: "shots", sources: still === undefined ? [] : [still], alt: label, small: true };
  return { id: shotsOf(id), text: "", streaming: false, plain: true, options: {}, content: [part] };
}

/** One that is not there is not drawn: a path in what a call printed may name a file it never wrote. With none of them there, their
 * room is kept: the small one's at the line's end, whatever is in it, and the row's under an open line (conversation.css
 * `.cv-tool-images`). */
export function readShots({ sources, alt, small }: ShotsPart, at: At): MetalPicture[] {
  const shown = sources.flatMap((src) => {
    if (src.startsWith("data:")) return returned(src, alt, at);
    const read = pictureFrom(src, alt, at, () => [pathName(src)], true);
    if (!Array.isArray(read)) return read;
    return small || !read.length ? [] : worded(src, alt, read, at);
  });
  return shown.length || !sources.length ? shown : [{ src: sources[0]!, alt, as: "none" }];
}

/** Its bytes are asked for as a prompt's are: they may be megabytes, and the row is sent again whenever it changes. */
function returned(src: string, alt: string, { reading }: At): MetalPicture {
  const { pictures, t } = reading.env;
  const id = heldId(src);
  const sent = { image: { id, mimeType: "", src }, alt };
  reading.answer(() => pictures.look(sent));
  const size = pictures.sizeOf(sent);
  if (pictures.endOf(sent)) return { src: "", id, alt, as: "card", name: alt || t("image.unavailable") };
  return { src: "", id, alt, ...(size && { w: size.width, h: size.height }), press: `pic:${id}` };
}
