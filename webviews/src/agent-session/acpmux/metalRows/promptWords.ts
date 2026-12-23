// What a prompt draws, as UserBubble.tsx, InlinePromptContent.tsx and PromptText.tsx draw it, for the app's rows.
import { parseAnnotatedPrompt } from "../annotations/annotationModel";
import { experimentArm } from "../../../experiments/experiment";
import type { AttachmentView } from "../composerSettings";
import { bubbleContent } from "../conversation/bubbleContent";
import { promptFoldKey } from "../conversation/chiefPromptBubbleModel";
import type { WordOptions } from "../conversation/markdownReads";
import {
  blockText,
  COLLAPSED_PROMPT_LINES,
  drawnBody,
  firstTypedPart,
  hasHugeTypedPart,
  headParts,
  HUGE_PROMPT_HEAD_CHARS,
  pastedFrom,
  promptHead,
  recordedBody,
  type PromptPart,
} from "../conversation/promptCollapse";
import { sentPasteJoin } from "../conversation/sentPasteJoin.experiment";
import { sentUIPick } from "../conversation/sentUIPickModel";
import type { SentVideo } from "../conversation/sentVideos";
import type { SkillWords } from "../conversation/skillWords";
import { typedLook } from "../conversation/typedText";
import { withoutDataUris } from "../inlineImages";
import type { AcpmuxRow, PromptContentPart } from "../model";
import { messageDisclosure, TOGGLE, type MetalEnv, type Press, type PromptWords } from "./drawn";
import type { LinePart, PromptBand, PromptContent, SentPiece } from "./md/prompt";
import { bandFile, filePiece, pickBlock, sentPiece, type Opens, type PieceEnv } from "./promptPieces";
import type { MetalRow } from "./schema";

/** What a prompt is read with besides its row: what its bubble takes from context. */
export type PromptEnv = PieceEnv & { skills: SkillWords; links: WordOptions; view: AttachmentView };

type Body = readonly ((PromptContentPart | PromptPart) & { huge?: boolean })[];

/** Before the name of a chip in the bubble that opens in place, in the action of a press on it. */
const PART = "part:";

export function promptWords(row: AcpmuxRow, env: PromptEnv): PromptWords {
  const content = bubbleContent(row, row.text ?? "", env.skills, env.view);
  const { row: shown, inBubble, videos } = content;
  const pictures: SentPiece[] = content.images
    ? [
        ...videos.map((video) => ({ as: "clip" as const, video })),
        ...(shown.images ?? []).map((image) => ({ as: "picture" as const, picture: { image } })),
      ]
    : [];
  const files = content.filed ? content.files!.map((file) => bandFile(file, env)) : [];
  const own = (over?: true) => [...band("images", pictures, over), ...band("files", files, over)];
  const loose = content.loose.map((image) => ({ as: "picture" as const, picture: { image } }));
  const strip = content.strip.map((part) => sentPiece(part, videos, env));
  const annotations = parseAnnotatedPrompt(row.text ?? "")?.annotations ?? [];
  const over = [
    ...(annotations.length ? band("files", [{ as: "notes", annotations }], true) : []),
    ...(inBubble ? [] : own(true)),
    ...band("images", loose, true),
    ...band("placed", strip, true),
  ];
  const under = inBubble ? own() : [];
  const join = experimentArm(sentPasteJoin);
  let body: Body = [];
  if (content.bubble)
    body = content.ordered ? drawnBody(content.parts, join) : recordedBody(content.text, shown.pasted ?? [], join);
  const huge = hasHugeTypedPart(body);
  const first = content.ordered ? firstTypedPart(body) : 0;
  return {
    text: shown.text ?? content.text,
    options: { ...env.links, thumbnails: false, tools: true, commonmark: true },
    drawn: (opens) => {
      const read = (parts: Body, folded: boolean) => bodyOf(parts, { first, folded, videos, env, opens });
      const whole = read(body, false);
      const cut = huge || whole.some(isLongPaste);
      return {
        folds: cut ? "always" : mayFold(whole) ? "tall" : "never",
        content: (folded) => [...over, ...(folded && cut ? read(huge ? headOf(body) : body, true) : whole), ...under],
      };
    },
  };
}

const headOf = (body: Body): Body =>
  headParts(body, HUGE_PROMPT_HEAD_CHARS, (part) => (part.kind === "text" ? part.text : undefined));

const band = (look: PromptBand["look"], pieces: readonly SentPiece[], over?: true): PromptBand[] =>
  pieces.length ? [{ type: "band", look, pieces, ...(over && { over }) }] : [];

type Read = {
  /** The part that starts the prompt. */
  first: number;
  /** A paste is its head. */
  folded: boolean;
  videos: readonly SentVideo[];
  env: PromptEnv;
  opens: (part: string) => boolean;
};

/** What the bubble draws of `body`: one run of lines until a Markdown part, a paste or a pick, which are blocks. */
function bodyOf(body: Body, { first, folded, videos, env, opens }: Read): PromptContent {
  const { t, skills } = env;
  // A bubble never draws a picture's bytes: it says "Image" in their place.
  const show = (part: string) => withoutDataUris(part, t("image.viewer"));
  const out: PromptContent[number][] = [];
  let line: LinePart[] | undefined;
  const put = (part: LinePart) => {
    if (!line) out.push({ type: "line", parts: (line = []) });
    line.push(part);
  };
  const block = (part: PromptContent[number]) => {
    out.push(part);
    line = undefined;
  };
  const paste = (text: string, label?: string) => {
    const shown = folded ? promptHead(text, HUGE_PROMPT_HEAD_CHARS) : text;
    block({ type: "ready", block: { b: "paste", ...(label && { label }), t: shown } });
  };
  const chip = (part: string): Opens => ({ press: PART + part, open: opens(part) });
  const typed = (text: string, slot: string, look: { plain?: boolean; lead: boolean }) => {
    const read = typedLook(text, show, { ...look, words: skills });
    if (read.as === "words") put(read);
    else if (read.as === "markdown") block({ type: "markdown", text: read.text, skills: read.skills });
    else
      read.segments.forEach((segment, at) => {
        if (segment.kind === "text") typed(segment.text, slot, { ...look, lead: at === read.first });
        else block({ type: "ready", block: pickBlock(segment, chip(`${slot}:pick:${at}`), t) });
      });
  };
  for (const [at, part] of body.entries()) {
    if (part.kind === "text") {
      // Two text parts side by side read as the recorded text does.
      if (body[at - 1]?.kind === "text") put({ as: "words", text: "\n", plain: true });
      typed(part.text, `typed:${at}`, { plain: part.huge, lead: at === first });
      continue;
    }
    if (part.kind === "paste" || (part.kind === "pasted" && part.text)) {
      paste(part.text!, pastedFrom(t, part.text!));
      continue;
    }
    // A text file with no file behind it opens to its words.
    const stored = part.kind === "file" ? blockText(part) : undefined;
    if (part.kind !== "file" || !stored) {
      put(sentPiece(part, videos, env));
      continue;
    }
    const opening = chip(`paste:${at}`);
    const pick = sentUIPick(stored);
    if (pick) {
      block({ type: "ready", block: pickBlock(pick, opening, t) });
      continue;
    }
    const { name, size, mimeType, source } = part;
    put({ as: "ready", piece: filePiece({ name, size, mimeType, source }, env, undefined, opening) });
    if (opening.open) paste(stored);
  }
  return out;
}

const isLongPaste = (part: PromptContent[number]) =>
  part.type === "ready" && part.block.b === "paste" && part.block.t.length > HUGE_PROMPT_HEAD_CHARS;

/** Characters in a line of the narrowest bubble, about. */
const NARROW_LINE = 20;
/** Lines a picture, a chip, a pick and an opened one are as tall as, about. */
const TALL = { picture: 9, clip: 9, ready: 2, notes: 0, pick: 3, opened: 14 };

/** A heading or a table's row is taller than a line. */
const linesOf = (text: string) => text.length / NARROW_LINE + 2 * (text.split("\n", COLLAPSED_PROMPT_LINES).length - 1);

/** Whether `content` can be taller than a folded prompt somewhere: the app, which lays it out, decides. */
function mayFold(content: PromptContent): boolean {
  let lines = 0;
  for (const part of content) {
    if (part.type === "markdown") lines += linesOf(part.text);
    else if (part.type === "line")
      for (const one of part.parts) lines += one.as === "words" ? linesOf(one.text) : TALL[one.as];
    else if (part.type === "ready" && part.block.b === "paste") lines += linesOf(part.block.t) + 1;
    else if (part.type === "ready" && part.block.b === "strip")
      lines += part.block.pieces.some((piece) => piece.p === "pick" && piece.open) ? TALL.opened : TALL.pick;
  }
  return lines >= COLLAPSED_PROMPT_LINES;
}

/** What the prompt draws now, its fold on its `bubble`, folded as the reader left it; and what a press in it does. */
export function drawWords(
  bubble: MetalRow,
  row: AcpmuxRow,
  { drawn }: PromptWords,
  env: MetalEnv,
): { content: PromptContent; press: Press } {
  const key = promptFoldKey(row.id);
  const fold = () => messageDisclosure(row.id, key);
  const chip = (part: string) => messageDisclosure(row.id, `${key}:${part}`);
  const { folds, content } = drawn((part) => chip(part).open);
  const press = (action: string) => {
    if (action === TOGGLE) return fold().press(action);
    if (!action.startsWith(PART)) return;
    const { open, press: turn } = chip(action.slice(PART.length));
    // What opens is never behind the prompt's fold.
    if (!open && !fold().open) void fold().press(action);
    void turn(action);
  };
  if (folds === "never") return { content: content(false), press };
  bubble.fold = { more: env.t("message.more"), less: env.t("message.less"), ...(folds === "always" && { head: true }) };
  bubble.toggle = TOGGLE;
  const { open } = fold();
  if (open) bubble.open = true;
  return { content: content(!open), press };
}
