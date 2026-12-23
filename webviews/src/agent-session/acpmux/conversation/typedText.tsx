// One typed block of a sent prompt: how it draws, and a literal one's words as elements. PromptText.tsx draws them, and
// the app's Metal transcript is sent them (metalRows/promptWords.ts), so the two read a prompt by one rule.
import { Fragment, type ReactNode } from "react";
import { CmuxLinkChip } from "../chips/CmuxLinkChip";
import { UrlChip } from "../chips/LinkChips";
import { githubRefLabel } from "../chips/linkChipsModel";
import { withForeignFiles } from "../chips/linkedText";
import { foreignFileIds, textLinks } from "../chips/paths";
import { ToolBadge } from "../chips/ToolBadge";
import { deeplinks } from "../composer/deeplinks";
import { toolOfHref, toolWords } from "../toolMentions";
import { cmuxLinkTarget } from "./cmuxLinks";
import { isHugePrompt } from "./promptCollapse";
import { isPromptMarkdown } from "./promptMarkdown";
import { sentUIPickSegments, type SentPromptSegment } from "./sentUIPickModel";
import { markdownSkillWords, type SkillWords } from "./skillWords";
import { SoftBroken } from "./softBreaks";
import { softBreaks } from "./softBreaksModel";
import { withSkillWords } from "./withSkillWords";

/// Literal words: `plain`, as one text node (a huge prompt's); else a skill's `/name` draws as the composer's command
/// words do, its description on hover, and the prompt's first word lights for any command of `leading`, as in the
/// composer (a sent `/compact`).
type Commands = SkillWords["words"];
export type LiteralLook = { as: "words"; text: string; plain?: true; skills?: Commands; leading?: Commands };

export type TypedLook =
  | LiteralLook
  | { as: "markdown"; text: string; skills: Commands }
  /// `first`: the segment with the prompt's first words, -1 for none. A pick before it is an attachment placed in the
  /// text, which the composer's first word skips too.
  | { as: "picks"; segments: SentPromptSegment[]; first: number };

/// How `text` draws. `show`: how it reads in the bubble (a `data:` image as its name). `plain`: it is a huge prompt's part.
/// `lead`: it starts the prompt.
export function typedLook(
  text: string,
  show: (text: string) => string,
  { plain, lead, words }: { plain?: boolean; lead: boolean; words: SkillWords },
): TypedLook {
  const segments = sentUIPickSegments(text);
  if (segments) {
    const first = segments.findIndex((segment) => segment.kind === "text" && segment.text.trim());
    return { as: "picks", segments, first: lead ? first : -1 };
  }
  const shown = show(text);
  if (plain || isHugePrompt(text)) return { as: "words", text: shown, plain: true };
  // The Markdown renderer reads skills by name in its own text runs.
  if (isPromptMarkdown(text))
    return { as: "markdown", text: shown, skills: lead ? markdownSkillWords(shown, words) : words.words };
  return { as: "words", text: shown, skills: words.words, leading: lead ? words.leading : undefined };
}

export function typedWords({ text, plain, skills, leading }: LiteralLook): ReactNode {
  if (plain) return plainWithForeignFiles(text);
  if (!skills || !(skills.size || leading?.size) || !text.includes("/")) return literalText(text);
  return withSkillWords(text, skills, (piece, key) => <Fragment key={key}>{literalText(piece)}</Fragment>, leading);
}

/// A huge prompt's drawn text (#29840): one literal text node but for provider file ids, each its
/// `ForeignFileRef`. One scan over the drawn text; past `MAX_PLAIN_FOREIGN_IDS` ids it stays one
/// text node, so a prompt of ids alone never draws a node per id.
const MAX_PLAIN_FOREIGN_IDS = 64;

function plainWithForeignFiles(text: string): ReactNode {
  const ids = foreignFileIds(text, MAX_PLAIN_FOREIGN_IDS);
  if (!ids.length || ids.length > MAX_PLAIN_FOREIGN_IDS) return text;
  return withForeignFiles(text, "f", (piece) => [piece], ids);
}

/// Literal prompt text with each bare web address a link (UrlChip, as in a reply) and each cmux app
/// link (`cmux://workspace/…`, `cmux-nightly://agent/…`) a link the host opens in the app, as a
/// reply's app link draws (Markdown.tsx); the rest keeps its break points (softBreaks.tsx).
function literalText(text: string): ReactNode {
  // `@computer-use` and `@browser-use` draw as their badges, as the composer drew them (chips/ToolBadge.tsx).
  const tools = toolWords(text);
  if (tools.length) {
    const out: ReactNode[] = [];
    let at = 0;
    tools.forEach((word, index) => {
      if (word.start > at) out.push(<Fragment key={`w${index}`}>{literalText(text.slice(at, word.start))}</Fragment>);
      out.push(<ToolBadge key={`b${index}`} tool={toolOfHref(word.href)!.id} />);
      at = word.end;
    });
    if (at < text.length) out.push(<Fragment key="wt">{literalText(text.slice(at))}</Fragment>);
    return <>{out}</>;
  }
  const links = text.includes("://") ? promptLinks(text) : [];
  if (!links.length) return <>{withForeignFiles(text, "f", softBreaks)}</>;
  const out: ReactNode[] = [];
  let at = 0;
  links.forEach((link, index) => {
    if (link.start > at) out.push(...withForeignFiles(text.slice(at, link.start), `t${index}`, softBreaks));
    const plain = link.app ? (
      // A plain anchor, so the click takes the host's link path (opened in the app).
      <a key={`a${index}`} className="cv-link is-app" href={link.value}>
        <SoftBroken text={link.value} />
      </a>
    ) : (
      <UrlChip key={`u${index}`} href={link.value}>
        {githubRefLabel(link.value) ?? link.value}
      </UrlChip>
    );
    // A cmux link (a workspace, a tab, a chat; cmux.com's agent link too) draws as what it names
    // once the page knows it, else as the link (chips/CmuxLinkChip.tsx).
    out.push(
      link.app || isCmuxLink(link.value) ? (
        <CmuxLinkChip key={`c${index}`} href={link.value} fallback={plain} />
      ) : (
        plain
      ),
    );
    at = link.end;
  });
  if (at < text.length) out.push(...withForeignFiles(text.slice(at), "tail", softBreaks));
  return <>{out}</>;
}

/// Whether a web link is one of cmux's (`https://cmux.com/deeplink/agent?…`), which names a chat.
const isCmuxLink = (href: string) => href.includes("/deeplink/") && cmuxLinkTarget(href) !== undefined;

/// The links of a literal prompt, in order: its web addresses and its cmux app links.
function promptLinks(text: string): { start: number; end: number; value: string; app: boolean }[] {
  const web = textLinks(text)
    .filter((link) => link.kind === "url")
    .map((link) => ({ start: link.start, end: link.end, value: link.value, app: false }));
  const app = deeplinks(text)
    .filter((link) => !link.href.startsWith("https:"))
    .map((link) => ({ start: link.start, end: link.end, value: link.href, app: true }));
  if (!app.length) return web;
  const free = web.filter((link) => !app.some((other) => link.start < other.end && other.start < link.end));
  return [...free, ...app].sort((a, b) => a.start - b.start);
}
