// What a prompt's bubble has in it besides Markdown, read as the bubble draws it (conversation/InlinePromptContent.tsx,
// PromptText.tsx): the words as they were typed, and what was sent at a place in them.
import { annotationChipLabel } from "../../annotations/annotationChipLayout";
import { numberedAnnotations, type ResponseAnnotation } from "../../annotations/annotationModel";
import type { AttachmentSource } from "../../attachments";
import { sourceLabel } from "../../composer/sourceBadgeModel";
import type { SentVideo } from "../../conversation/sentVideos";
import { typedWords, type LiteralLook } from "../../conversation/typedText";
import { sentImageSize, sentVideoSize } from "../../conversation/userBubbleModel";
import { knownVideo, videoLabel, withVideoInfo } from "../../conversation/videoReads";
import type { Translate } from "../../i18n";
import { imageLabel } from "../../imageLabel";
import { ICON, pictureId, type SentPicture } from "../pictures";
import { isAway } from "./chips";
import type { MetalBand, MetalBadge, MetalBlock, MetalPiece, MetalSpan } from "./schema";
import { inlineOf, spansOf, type At } from "./spans";

/** Something sent in a line or a band: ready as it is, or drawn by what the page knows of it by then. */
export type SentPiece =
  | { as: "ready"; piece: MetalPiece }
  /** `file`: what is drawn while the picture cannot be: it went as its file's link. */
  | { as: "picture"; picture: SentPicture; file?: MetalPiece }
  | { as: "clip"; video: SentVideo }
  /** The response annotations sent with it, as one chip. */
  | { as: "notes"; annotations: readonly ResponseAnnotation[] };

export type LinePart = LiteralLook | SentPiece;

/** Typed words and what stands between them, in one run of lines. */
export type PromptLine = { type: "line"; parts: readonly LinePart[] };

/** Pieces with no place in the words, at the bubble's end, or `over` it. */
export type PromptBand = { type: "band"; look: MetalBand["look"]; pieces: readonly SentPiece[]; over?: true };

/** `ready`: a block no answer changes, a paste or a pick. */
export type PromptPart = PromptLine | PromptBand | { type: "ready"; block: MetalBlock };

/** What a prompt draws, in its order. A Markdown part is drawn with the prompt's options and its own `skills`. */
export type PromptContent = readonly (
  | PromptPart
  | { type: "markdown"; text: string; skills: ReadonlyMap<string, string> }
)[];

export function readLine({ parts }: PromptLine, at: At): MetalBlock {
  const spans: MetalSpan[] = [];
  parts.forEach((part, index) => {
    if (part.as === "words") {
      // A line break at the end of a run of lines starts no line.
      const text = index === parts.length - 1 ? part.text.replace(/\n$/, "") : part.text;
      spansOf(typedWords(text === part.text ? part : { ...part, text }), at, spans);
      return;
    }
    const piece = readPiece(part, at);
    if (piece) spans.push({ t: "", piece });
  });
  return { b: "w", i: inlineOf(spans) };
}

/** A band with nothing left in it is not drawn. */
export function readBand({ look, pieces }: PromptBand, at: At): MetalBlock[] {
  const drawn = pieces.flatMap((piece) => readPiece(piece, at) ?? []);
  return drawn.length ? [{ b: "strip", look, pieces: drawn }] : [];
}

function readPiece(sent: SentPiece, at: At): MetalPiece | undefined {
  switch (sent.as) {
    case "ready":
      return sent.piece;
    case "picture":
      return sent.file && isAway(at) ? sent.file : readPicture(sent.picture, sent.file, at);
    case "clip":
      return readClip(sent.video, at);
    case "notes": {
      const { t } = at.reading.env;
      const label = () => annotationChipLabel(t, numberedAnnotations(sent.annotations, undefined, false));
      return { p: "notes", label: at.reading.answer(label) };
    }
  }
}

export function badgeOf(source: AttachmentSource | undefined, t: Translate): { badge?: MetalBadge } {
  const title = sourceLabel(t, source);
  return source?.bundleId && title ? { badge: { id: `${ICON}${source.bundleId}`, title } } : {};
}

/** A picture as its bubble draws it (UserBubble.tsx `SentImage`); undefined for one acpmux no longer has. */
function readPicture(picture: SentPicture, file: MetalPiece | undefined, { reading }: At): MetalPiece | undefined {
  const { pictures, t } = reading.env;
  reading.answer(() => pictures.look(picture));
  const { image } = picture;
  const end = pictures.endOf(picture);
  if (end && file) return file;
  if (end === "missing") return undefined;
  const id = pictureId(picture);
  const natural = pictures.sizeOf(picture);
  const { width: w, height: h } = sentImageSize(natural ?? {});
  const piece = { p: "pic" as const, id, w, h };
  if (end)
    return {
      ...piece,
      label: t("image.failed"),
      as: "failed",
      ...(end === "failed" && { word: t("composer.retryAttachment"), press: `again:${id}` }),
    };
  return {
    ...piece,
    label: imageLabel(t, { name: image.name, ...natural }),
    press: `pic:${id}`,
    ...badgeOf(image.source, t),
  };
}

/** A clip's tile (SentVideoTile.tsx): its frame comes with the prompt, else from what the host reads of its file. */
function readClip(sent: SentVideo, { reading }: At): MetalPiece {
  const { clips, pictures, t } = reading.env;
  const { path, name } = sent;
  const info = sent.poster ? undefined : reading.answer(() => knownVideo(path));
  if (!sent.poster && !info) reading.asks.push(() => clips.read(path));
  const video = info ? withVideoInfo(sent, info) : sent;
  const poster = video.poster && { image: video.poster, poster: true as const };
  if (poster) reading.answer(() => pictures.look(poster));
  const { width: w, height: h } = sentVideoSize(video);
  const refused = reading.answer(() => clips.refuses(sent));
  return {
    p: "clip",
    ...(poster && pictures.endOf(poster) !== "missing" && { id: pictureId(poster) }),
    w,
    h,
    label: videoLabel(t, video),
    title: name,
    ...(video.length && { time: video.length }),
    ...(refused && { word: t("media.cantPlayHere") }),
    press: `clip:${path}`,
  };
}
