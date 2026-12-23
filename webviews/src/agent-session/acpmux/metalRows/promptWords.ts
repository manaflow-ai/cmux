// What a prompt draws, as UserBubble.tsx, InlinePromptContent.tsx and PromptText.tsx draw it, for the app's rows.
import { experimentArm } from "../../../experiments/experiment";
import type { AttachmentView } from "../composerSettings";
import { bubbleContent } from "../conversation/bubbleContent";
import type { WordOptions } from "../conversation/markdownReads";
import {
  COLLAPSED_PROMPT_LINES,
  drawnBody,
  firstTypedPart,
  hasHugeTypedPart,
  headParts,
  HUGE_PROMPT_HEAD_CHARS,
  recordedBody,
  type PromptPart,
} from "../conversation/promptCollapse";
import { sentPasteJoin } from "../conversation/sentPasteJoin.experiment";
import type { SkillWords } from "../conversation/skillWords";
import { typedLook } from "../conversation/typedText";
import type { Translate } from "../i18n";
import { withoutDataUris } from "../inlineImages";
import type { AcpmuxRow, PromptContentPart, PromptImage } from "../model";
import { disclosure, TOGGLE, type MetalEnv, type PromptWords, type Press } from "./drawn";
import type { LinePart, PromptBand, PromptContent } from "./md/prompt";
import type { MetalRow } from "./schema";

/** What a prompt is read with besides its row: what its bubble takes from context. */
export type PromptEnv = { t: Translate; skills: SkillWords; links: WordOptions; view: AttachmentView };

type Body = readonly ((PromptContentPart | PromptPart) & { huge?: boolean })[];

/** Undefined for one with something the rows have no shape for: a file, a clip, another agent's paste, a pick. */
export function promptWords(row: AcpmuxRow, env: PromptEnv): PromptWords | undefined {
  const content = bubbleContent(row, row.text ?? "", env.skills, env.view);
  const { row: shown, inBubble } = content;
  if (content.filed || content.videos.length) return undefined;
  const strip = content.strip.flatMap((part) => (part.kind === "image" ? [part] : []));
  if (strip.length < content.strip.length) return undefined;
  const own = content.images ? (shown.images ?? []) : [];
  const join = experimentArm(sentPasteJoin);
  let body: Body = [];
  if (content.bubble)
    body = content.ordered ? drawnBody(content.parts, join) : recordedBody(content.text, shown.pasted ?? [], join);
  const first = content.ordered ? firstTypedPart(body) : 0;
  const whole = bodyOf(body, first, env);
  if (!whole) return undefined;
  const huge = hasHugeTypedPart(body);
  const over = [
    ...(inBubble ? [] : band("images", own, true)),
    ...band("images", content.loose, true),
    ...band("placed", strip, true),
  ];
  const under = inBubble ? band("images", own) : [];
  return {
    text: shown.text ?? content.text,
    options: { ...env.links, thumbnails: false, tools: true, commonmark: true },
    folds: huge ? "always" : mayFold(body) ? "tall" : "never",
    content: (folded) => [...over, ...((folded && huge && bodyOf(headOf(body), first, env)) || whole), ...under],
  };
}

const headOf = (body: Body): Body =>
  headParts(body, HUGE_PROMPT_HEAD_CHARS, (part) => (part.kind === "text" ? part.text : undefined));

const band = (look: PromptBand["look"], images: readonly PromptImage[], over?: true): PromptBand[] =>
  images.length ? [{ type: "band", look, pictures: images.map((image) => ({ image })), ...(over && { over }) }] : [];

/** What the bubble draws of `body`, whose part `first` starts the prompt: one run of lines until a Markdown part. */
function bodyOf(body: Body, first: number, { t, skills }: PromptEnv): PromptContent | undefined {
  // A bubble never draws a picture's bytes: it says "Image" in their place.
  const show = (part: string) => withoutDataUris(part, t("image.viewer"));
  const out: PromptContent[number][] = [];
  let line: LinePart[] | undefined;
  const put = (part: LinePart) => {
    if (!line) out.push({ type: "line", parts: (line = []) });
    line.push(part);
  };
  for (const [at, part] of body.entries()) {
    if (part.kind === "image") {
      put({ as: "picture", picture: { image: part } });
      continue;
    }
    if (part.kind !== "text") return undefined;
    const look = typedLook(part.text, show, { plain: part.huge, lead: at === first, words: skills });
    if (look.as === "picks") return undefined;
    // Two text parts side by side read as the recorded text does.
    if (body[at - 1]?.kind === "text") put({ as: "words", text: "\n", plain: true });
    if (look.as === "words") put(look);
    else {
      out.push({ type: "markdown", text: look.text, skills: look.skills });
      line = undefined;
    }
  }
  return out;
}

/** Characters in a line of the narrowest bubble, about. */
const NARROW_LINE = 20;
/** Lines a picture is as tall as, about. */
const PICTURE_LINES = 9;

/** Whether `body` can be taller than a folded prompt somewhere: the app, which lays it out, decides. */
function mayFold(body: Body): boolean {
  let lines = 0;
  for (const part of body) {
    if (part.kind === "image") lines += PICTURE_LINES;
    if (part.kind !== "text") continue;
    const breaks = part.text.split("\n", COLLAPSED_PROMPT_LINES).length - 1;
    // A heading or a table's row is taller than a line.
    lines += part.text.length / NARROW_LINE + 2 * breaks;
  }
  return lines >= COLLAPSED_PROMPT_LINES;
}

/** What the prompt draws now, its fold on its `bubble`, folded as the reader left it; and the press of that fold. */
export function drawWords(
  bubble: MetalRow,
  row: AcpmuxRow,
  { folds, content }: PromptWords,
  env: MetalEnv,
): { content: PromptContent; press?: Press } {
  if (folds === "never") return { content: content(false) };
  const { open, press } = disclosure(env, row.id, `prompt:${row.id}`, false);
  bubble.fold = { more: env.t("message.more"), less: env.t("message.less"), ...(folds === "always" && { head: true }) };
  bubble.toggle = TOGGLE;
  if (open) bubble.open = true;
  return { content: content(!open), press };
}
