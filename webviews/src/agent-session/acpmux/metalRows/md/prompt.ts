// What a prompt's bubble has in it besides Markdown, read as the bubble draws it (conversation/InlinePromptContent.tsx,
// PromptText.tsx): the words as they were typed, and what was sent at a place in them.
import { sourceLabel } from "../../composer/sourceBadgeModel";
import { typedWords, type LiteralLook } from "../../conversation/typedText";
import { sentImageSize } from "../../conversation/userBubbleModel";
import { imageLabel } from "../../imageLabel";
import { ICON, pictureId, type SentPicture } from "../pictures";
import type { MetalBand, MetalBlock, MetalPiece, MetalSpan } from "./schema";
import { inlineOf, spansOf, type At } from "./spans";

export type LinePart = LiteralLook | { as: "picture"; picture: SentPicture };

/** Typed words and what stands between them, in one run of lines. */
export type PromptLine = { type: "line"; parts: readonly LinePart[] };

/** Pieces with no place in the words, at the bubble's end, or `over` it. */
export type PromptBand = { type: "band"; look: MetalBand["look"]; pictures: readonly SentPicture[]; over?: true };

export type PromptPart = PromptLine | PromptBand;

/** What a prompt draws, in its order. A Markdown part is drawn with the prompt's options and its own `skills`. */
export type PromptContent = readonly (
  | PromptPart
  | { type: "markdown"; text: string; skills: ReadonlyMap<string, string> }
)[];

export function readLine({ parts }: PromptLine, at: At): MetalBlock {
  const spans: MetalSpan[] = [];
  for (const part of parts) {
    if (part.as === "words") {
      spansOf(typedWords(part), at, spans);
      continue;
    }
    const piece = readPicture(part.picture, at);
    if (piece) spans.push({ t: "", piece });
  }
  return { b: "w", i: inlineOf(spans) };
}

/** A band with nothing left in it is not drawn. */
export function readBand({ look, pictures }: PromptBand, at: At): MetalBlock[] {
  const pieces = pictures.flatMap((picture) => readPicture(picture, at) ?? []);
  return pieces.length ? [{ b: "strip", look, pieces }] : [];
}

/** A picture as its bubble draws it (UserBubble.tsx `SentImage`); undefined for one acpmux no longer has. */
function readPicture(picture: SentPicture, { reading }: At): MetalPiece | undefined {
  const { pictures, t } = reading.env;
  reading.answer(() => pictures.look(picture));
  const { image } = picture;
  const end = pictures.endOf(picture);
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
  const { source } = image;
  const from = sourceLabel(t, source);
  return {
    ...piece,
    label: imageLabel(t, { name: image.name, ...natural }),
    press: `pic:${id}`,
    ...(source?.bundleId && from && { badge: { id: `${ICON}${source.bundleId}`, title: from } }),
  };
}
