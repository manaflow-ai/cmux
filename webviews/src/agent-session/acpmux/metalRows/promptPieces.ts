// What was sent with a prompt besides its words, as its bubble draws each: a picture, a clip or a file
// (conversation/UserBubble.tsx, InlinePromptContent.tsx, FileAttachment.tsx), something picked on a page
// (conversation/SentUIPick.tsx), another agent's paste (conversation/PromptText.tsx `PastedText`).
import { isBrowserPick, browserPickRows } from "../composer/browserPickModel";
import { LABEL_SEPARATOR } from "../composer/pastedTextChipModel";
import { sourceLabel, withSourceLabel } from "../composer/sourceBadgeModel";
import { uiPickRows } from "../composer/uiPickModel";
import { sentVideoOf, type SentVideo } from "../conversation/sentVideos";
import { linkedImagePath } from "../conversation/userBubbleModel";
import type { FileAttachmentInfo } from "../FileAttachment";
import { attachmentPath, fileLook, fileSizeLabel, shownFileSize } from "../fileAttachmentModel";
import type { Translate } from "../i18n";
import type { PromptContentPart } from "../model";
import { badgeOf, type SentPiece } from "./md/prompt";
import type { MetalBlock, MetalPiece } from "./md/schema";

/** `added`: what a sent file did for the turn, in place of its size (the Transcript Work Log). */
export type PieceEnv = { t: Translate; language: string; added: string | undefined };

/** A chip that opens in place: the action of a press on it, and whether it is open. */
export type Opens = { press: string; open: boolean };

type Attached = Exclude<PromptContentPart, { kind: "text" }>;
type SentFile = Exclude<Attached, { kind: "image" }> | FileAttachmentInfo;

/** What a part acpmux recorded is drawn as, in a line or over the bubble. */
export function sentPiece(part: Attached, videos: readonly SentVideo[], env: PieceEnv): SentPiece {
  if (part.kind === "image") return { as: "picture", picture: { image: part } };
  const video = sentVideoOf(part, videos);
  if (video) return { as: "clip", video };
  const { name, size, mimeType, source, uri } = part;
  return shownFile(part, filePiece({ name, size, mimeType, source, path: attachmentPath(uri) }, env, env.added));
}

/** A file of a prompt whose attachments have no place. */
export const bandFile = (file: FileAttachmentInfo, env: PieceEnv): SentPiece => shownFile(file, filePiece(file, env));

/** An image that went as its file's link is its picture, while that can be read. */
function shownFile(file: SentFile, piece: MetalPiece): SentPiece {
  const path = linkedImagePath(file);
  if (path === undefined) return { as: "ready", piece };
  const { name, mimeType, source } = file;
  const image = { id: `file:${path}`, mimeType: mimeType || "image/png", name, ...(source && { source }) };
  return { as: "picture", picture: { image, path }, file: piece };
}

const pressOf = (opens: Opens | undefined) =>
  opens && { press: opens.press, ...(opens.open && { open: true as const }) };

export function filePiece(file: FileAttachmentInfo, env: PieceEnv, note?: string, opens?: Opens): MetalPiece {
  const { t, language } = env;
  const { icon, head, tail } = fileLook(file.name);
  const after = note ?? (icon === "folder" ? undefined : fileSizeLabel(shownFileSize(file), language));
  return {
    p: "file",
    icon,
    head,
    ...(tail && { tail }),
    ...(after && { after }),
    title: withSourceLabel(file.path ?? file.name, sourceLabel(t, file.source))!,
    ...badgeOf(file.source, t),
    ...pressOf(opens),
  };
}

export function pickBlock({ name, text }: { name: string; text: string }, opens: Opens, t: Translate): MetalBlock {
  const browser = isBrowserPick({ text }) ? browserPickRows(t, name, text) : undefined;
  const { title, caption } = browser ?? uiPickRows(t, name, text);
  const [head = name, ...rest] = title.map((part) => part.text);
  const piece: MetalPiece = {
    p: "pick",
    ...(browser ? { n: String(browser.number ?? "•") } : { icon: "pick" as const }),
    head,
    ...(rest.length > 0 && { tail: rest.map((part) => LABEL_SEPARATOR + part).join("") }),
    after: caption.map((part) => part.text).join(LABEL_SEPARATOR),
    press: opens.press,
    ...(opens.open && { open: true as const, report: text, less: t("composer.chip.collapse") }),
  };
  return { b: "strip", look: "picks", pieces: [piece] };
}
