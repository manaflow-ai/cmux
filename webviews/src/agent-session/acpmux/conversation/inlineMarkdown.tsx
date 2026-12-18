import { Fragment, type ReactNode } from "react";
import { appHref, safeHref } from "../model";
import { needsYouListOff, needsYouTarget, openNeedsYou } from "../needsYou/links";
import { MathInline } from "./Math";
import { codeSpans } from "../slashCommands";
import { ForeignFileRef, PathChip, SiblingFileChip, UrlChip } from "../chips/LinkChips";
import { githubRefLabel } from "../chips/linkChipsModel";
import { isBareFileName, ReplyFoldersContext } from "../chips/replyFolders";
import { CodeBroken } from "./softBreaks";
import { codePath, foreignFileId, isTemplatePath, linkPath, pathName, lineOf, relativeCodePath } from "../chips/paths";
import { StartedSessionChip } from "../started/StartedSessionCard";
import { CmuxLinkChip } from "../chips/CmuxLinkChip";
import { cmuxLinkTarget } from "./cmuxLinks";
import { type StartedMentions } from "../started/startedSessionCardModel";
import { isAgentMotionOff } from "../../shared/motion";
import { animateScroll } from "../threadMinimap/scrollMotion";
import { SessionRefCode } from "./SessionRef";
import { agentRef } from "./sessionRefs";
import { JUMP_CURVE, jumpDuration } from "../threadMinimap/model";
import { capDataUrls, linkKind } from "./markdownModel";
import { parseInline, type InlineNode } from "./inlineParser";
import { ArxivMark, GitHubMark, Globe } from "./icons";
import { FileKindIcon } from "../chips/FileKindIcon";
import { NeedsYouMark } from "../needsYou/NeedsYouMark";
import { proseText } from "./proseText";
import { AnnotationRef } from "../annotations/AnnotationRef";
import { DIRECTIVE_RE } from "../annotations/annotationModel";
import { InlineImage } from "./InlineImage";
import { HelperLinkChip } from "./HelperLinkChip";
import { conversationHrefId, helperCodeTarget, type HelperLinkIndex } from "./helperLinks";
import type { ClaimCheck } from "../model";

const linkIcon = (href: string) => {
  const kind = linkKind(href);
  if (kind === "github") return <GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />;
  if (kind === "citation") return <ArxivMark size={16} className="cv-link__icon" />;
  if (kind === "file") return <FileKindIcon path={href} className="cv-link__icon" />;
  return <Globe size={16} className="cv-link__icon" />;
};

/* ---------------- Inline ---------------- */

export type InlineOptions = {
  /** A finished reply's checked claims: each phrase draws inside its mark (ClaimMark.tsx). */
  claims?: readonly ClaimCheck[];
  /** Icon drawn before a link's text; default `linkIcon` below. */
  linkIcon?: (href: string) => ReactNode | null;
  /** The reply's footnotes: each id's number and the element id of its note. */
  notes?: FootnoteNumbers;
  /** Long data URLs of this text, by the index their short stand-in names (`capDataUrls`). */
  dataRefs?: string[];
  /** Data URLs past the reply's total budget (MAX_REPLY_DATA_URLS): drawn as their name. */
  overBudget?: Set<string>;
  /** The workspace's GitHub `owner/repo`, used for bare issue references. */
  githubRepository?: string;
  /** Link GitHub references in prose; labels of an outer link disable this. */
  linkGithubReferences?: boolean;
  /** Link a bare `#N` too (default). Off in a quote: quoted words are someone else's, whose `#1`
   *  is rarely this repository's pull request (Leo 2026-10-29: "these auto render to the pr
   *  instead of just #1 #2..."). `owner/repo#N` and addresses still link there. */
  linkBareReferences?: boolean;
  /** The chats the open chat started, whose names draw as chips (started/startedSessions.ts). */
  started?: StartedMentions;
  /** Child helpers/subagents of this chat, matched ahead of bare GitHub commit SHAs and via `conversation://`. */
  helpers?: HelperLinkIndex;
  /** A sent prompt's skills by shown name, with their descriptions: each `/name` in the renderer's
   *  plain text draws as a skill word (SkillWord.tsx), never in code. */
  skills?: ReadonlyMap<string, string>;
  /** A sent prompt: each `@computer-use` / `@browser-use` in the renderer's plain text draws as its
   *  badge (chips/ToolBadge.tsx), as the composer drew it; never in code. */
  tools?: boolean;
  /** Inline code read as CommonMark reads it (slashCommands.ts codeSpans: a span closes on a run of
   *  as many backticks, so ``a ` b`` is one span), as a sent prompt's is. */
  commonmark?: boolean;
  /** The code spans `renderInline` set aside in this text (`commonmark`), by the index their stand-in
   *  names; set by the outermost call, read by the calls inside it. */
  codes?: string[];
  /** How a commit SHA draws: a GitHub chip (replies), or quiet monospace text that links to its
   *  commit when its repository is known (another agent's message, IncomingMessageCard.tsx). */
  commits?: "chip" | "quiet";
  /** An image path draws as a thumbnail too (default): under its sentence, or in its place in a
   *  paragraph of images. Off, only its chip: another machine's files in another agent's message
   *  (IncomingMessageCard.tsx). Markdown image syntax (`![shot](/a.png)`) still draws in place. */
  thumbnails?: boolean;
  /** A link's label (`linkLabel`): its paths, URLs and code paths draw as their text, never as
   *  chips of their own inside the link's chip (`[file:///a.html](file:///a.html)` drew two icons). */
  insideLink?: boolean;
};

export type FootnoteNumbers = { numbers: Map<string, number>; anchor: (id: string) => string };

/// `src/app.ts:12` keeps its line in the chip's label (the chip opens the file).
function lineLabel(path: string, written: string): string | undefined {
  const line = lineOf(written);
  return line ? `${pathName(path)}:${line}` : undefined;
}

/// Each code span of `source` (CommonMark, slashCommands.ts codeSpans) set aside for the inline
/// pass: a stand-in the pass reads as one plain span (a backtick, U+E000, its index, U+E001, a
/// backtick) takes its place, and `keptCode` gives its content back when the span draws. The
/// stand-in never reaches the page. A span of several backticks drops one space from each end of
/// its content when both have one, as CommonMark does.
function keepCodeSpans(source: string): { text: string; codes: string[] } | undefined {
  const spans = codeSpans(source);
  if (!spans.length) return undefined;
  const codes: string[] = [];
  let text = "";
  let last = 0;
  for (const span of spans) {
    let code = source.slice(span.inner[0], span.inner[1]);
    if (span.run > 1 && code.length > 2 && code.startsWith(" ") && code.endsWith(" ") && code.trim())
      code = code.slice(1, -1);
    text += `${source.slice(last, span.start)}\`\uE000${codes.length}\uE001\``;
    codes.push(code);
    last = span.end;
  }
  return { text: text + source.slice(last), codes };
}

/// A code span's content: the span `keepCodeSpans` set aside when `raw` is its stand-in.
function keptCode(raw: string, opts: InlineOptions): string {
  const kept = opts.codes && /^\uE000(\d+)\uE001$/.exec(raw);
  return kept ? (opts.codes![Number(kept[1])] ?? raw) : raw;
}

const NO_FOLDERS: readonly string[] = [];
/// The one folder a relative code path is looked up in: the session's own (the host resolves it).
const SESSION_FOLDER: readonly string[] = [""];

/// A link label that only repeats the link's own path (`[file:///a/b.html](file:///a/b.html)`,
/// also in code): the chip names the file, as a bare path's chip does.
/// A label with another line (`[a.ts:8](a.ts:9)`) keeps its own words.
function repeatsPath(label: string, href: string, path: string): boolean {
  const text = label.trim().replace(/^`([^`]+)`$/, "$1");
  return linkPath(text) === path && lineOf(text) === lineOf(href);
}

/// A link's label: inline Markdown, whose file names, paths and URLs are its text, never chips of
/// their own inside the link's chip (`insideLink`).
export function linkLabel(source: string, opts: InlineOptions): ReactNode {
  return (
    <ReplyFoldersContext.Provider value={NO_FOLDERS}>
      {renderInline(source, { ...opts, insideLink: true })}
    </ReplyFoldersContext.Provider>
  );
}

const DIRECTIVE_EXACT_RE = new RegExp(`^${DIRECTIVE_RE.source}$`);

/** Render inline Markdown (code, bold, italic, strikethrough, links, line breaks). */
export function renderInline(source: string, outer: InlineOptions = {}): ReactNode[] {
  const refs: string[] = [];
  const kept = outer.commonmark && !outer.codes ? keepCodeSpans(source) : undefined;
  const text = capDataUrls(kept ? kept.text : source, refs);
  const withCodes = kept ? { ...outer, codes: kept.codes } : outer;
  const opts = refs.length ? { ...withCodes, dataRefs: refs } : withCodes;
  return renderInlineNodes(parseInline(text), opts, "");
}

function renderInlineNodes(nodes: readonly InlineNode[], opts: InlineOptions, prefix: string): ReactNode[] {
  const out: ReactNode[] = [];
  let k = 0;
  for (const node of nodes) {
    const key = prefix ? `${prefix}.${k++}` : `${k++}`;
    switch (node.type) {
      case "text":
        out.push(...proseText(node.text, `t${key}`, opts));
        break;
      case "code": {
        const inner = keptCode(node.raw, opts);
        const named = opts.started?.mentions.find((mention) => mention.text === inner);
        // An annotation marker the agent put in code still reads as "Annotation N" (annotations/AnnotationRef.tsx).
        const directive = !opts.insideLink ? DIRECTIVE_EXACT_RE.exec(inner) : null;
        const helperCode = !opts.insideLink && opts.helpers ? helperCodeTarget(inner, opts.helpers) : undefined;
        if (directive)
          out.push(<AnnotationRef key={key} index={Number(directive[1])} id={directive[2] || undefined} />);
        else if (named)
          out.push(<StartedSessionChip key={key} mention={named} text={named.text} onOpen={opts.started!.open} />);
        else if (helperCode)
          out.push(
            <HelperLinkChip key={key} helper={helperCode}>
              {inner.trim()}
            </HelperLinkChip>,
          );
        else {
          const path = codePath(inner);
          const code = (
            <code key={key} className="cv-code">
              <CodeBroken text={inner} />
            </code>
          );
          // An agent link or a `HOST/NAME` (sessionRefs.ts): a link to the session when it is the
          // reader's (Leo, 2026-11-03: "these links aren't clickable"); a name stays code until then.
          const ref = path ? undefined : agentRef(inner);
          // A provider's file id in code is still one nobody here can open (chips/paths.ts).
          const foreign = path || ref ? undefined : foreignFileId(inner);
          const relative = path || ref || foreign ? undefined : relativeCodePath(inner);
          out.push(
            // Inside a link's label a code span stays code: the link's chip is the only chip.
            opts.insideLink ? (
              code
            ) : foreign ? (
              <ForeignFileRef key={key} id={foreign} />
            ) : ref ? (
              <SessionRefCode key={key} text={inner} agentRef={ref} fallback={code} />
            ) : path ? (
              <PathChip key={key} path={path} line={lineOf(inner)} written={inner} label={lineLabel(path, inner)} />
            ) : relative ? (
              // A path from the session's folder (`outputs/lab/a.html`): its chip when the host finds it.
              <SiblingFileChip key={key} name={relative} folders={SESSION_FOLDER} fallback={code} />
            ) : isBareFileName(inner) ? (
              // A file name with no folder: its chip when it is in a folder the reply names.
              <SiblingFileChip key={key} name={inner} fallback={code} />
            ) : (
              code
            ),
          );
        }
        break;
      }
      case "strong":
        out.push(<strong key={key}>{renderInlineNodes(node.children, opts, key)}</strong>);
        break;
      case "del":
        out.push(<del key={key}>{renderInlineNodes(node.children, opts, key)}</del>);
        break;
      case "em":
        out.push(<em key={key}>{renderInlineNodes(node.children, opts, key)}</em>);
        break;
      case "image":
        out.push(<InlineImage key={key} source={node.raw} opts={opts} />);
        break;
      case "link": {
        const href = safeHref(node.href);
        // A local path is a path chip; a link the pane will not open draws as its text; a web
        // link is a chip with its site's mark (chips/LinkChips.tsx).
        const path = linkPath(node.href);
        const labelOpts = {
          ...opts,
          githubRepository: undefined,
          linkGithubReferences: false,
          started: undefined,
          helpers: undefined,
          claims: undefined,
        };
        // A link to a session (`cmux://session/<id>`) the open chat started opens that chat.
        const linked = /^[a-z][\w+.-]*:\/\/session\/([\w-]+)$/i.exec(node.href)?.[1];
        const named = linked ? opts.started?.mentions.find((mention) => mention.sessionId === linked) : undefined;
        // An explicit `conversation://<id>` link resolves to a matching child helper/subagent or session.
        const convId = href ? undefined : conversationHrefId(node.href);
        const convHelper = convId
          ? (opts.helpers?.resolveConversation?.(convId) ?? opts.helpers?.resolve(convId, { exactAnyLength: true }))
          : undefined;
        const app = href ? undefined : appHref(node.href);
        // An agent pointing at an open ask (`cmux://needs-you/<permissionId>`, needsYou/links.ts):
        // a chip that opens the header's Needs you list on it, so the ask is never restated. With the
        // list off (not installed from the App Store) it draws as its text, like a link the pane will not open.
        const ask = href ? undefined : needsYouTarget(node.href);
        if (ask && needsYouListOff()) out.push(<Fragment key={key}>{linkLabel(node.label, labelOpts)}</Fragment>);
        else if (ask)
          out.push(
            <button key={key} type="button" className="cv-link is-needs-you" onClick={() => openNeedsYou(ask)}>
              <NeedsYouMark size={12} />
              {linkLabel(node.label, labelOpts)}
            </button>,
          );
        else if (named)
          out.push(<StartedSessionChip key={key} mention={named} text={node.label} onOpen={opts.started!.open} />);
        else if (convHelper)
          out.push(
            <HelperLinkChip key={key} helper={convHelper}>
              {linkLabel(node.label, labelOpts)}
            </HelperLinkChip>,
          );
        else if (path)
          out.push(
            <PathChip
              key={key}
              path={path}
              line={lineOf(node.href)}
              label={
                repeatsPath(node.label, node.href, path) ? lineLabel(path, node.href) : linkLabel(node.label, labelOpts)
              }
            />,
          );
        else if (app) {
          // A cmux app link: a plain anchor, so the click takes the host's link path (opened in the app).
          // One that names a chat or a place the page knows draws as its chip, with the author's label
          // (chips/CmuxLinkChip.tsx), as a bare link does (review of #38166).
          const label = linkLabel(node.label, labelOpts);
          const anchor = (
            <a className="cv-link is-app" href={app}>
              {label}
            </a>
          );
          out.push(
            cmuxLinkTarget(app) ? (
              <CmuxLinkChip key={key} href={app} label={label} fallback={anchor} />
            ) : (
              <Fragment key={key}>{anchor}</Fragment>
            ),
          );
        }
        // A template (`${variant}.png`) names no file: its text.
        else if (!href && isTemplatePath(node.href))
          out.push(<Fragment key={key}>{linkLabel(node.label, labelOpts)}</Fragment>);
        else if (linkKind(node.href) === "file")
          out.push(
            <span key={key} className="cv-link is-file">
              {(opts.linkIcon ?? linkIcon)(node.href)}
              {linkLabel(node.label, labelOpts)}
            </span>,
          );
        else if (!href) out.push(<Fragment key={key}>{linkLabel(node.label, labelOpts)}</Fragment>);
        else {
          // A label that is the address itself draws as a bare address does (`owner/repo#12`).
          const label =
            node.label.trim() === node.href
              ? (githubRefLabel(href) ?? node.label.trim())
              : linkLabel(node.label, labelOpts);
          const chip = (
            <UrlChip href={href} icon={linkKind(href) === "web" ? undefined : (opts.linkIcon ?? linkIcon)(href)}>
              {label}
            </UrlChip>
          );
          // cmux.com's agent link: the chat it names, with the author's label, once the page knows it.
          out.push(
            href.includes("/deeplink/") && cmuxLinkTarget(href) ? (
              <CmuxLinkChip key={key} href={href} label={label} fallback={chip} />
            ) : (
              <Fragment key={key}>{chip}</Fragment>
            ),
          );
        }
        break;
      }
      case "br":
        out.push(<br key={key} />);
        break;
      case "displayMath":
        out.push(<MathInline key={key} tex={node.tex} display />);
        break;
      case "inlineMath":
        out.push(<MathInline key={key} tex={node.tex} />);
        break;
      case "escape":
        out.push(node.char);
        break;
      case "footnote": {
        const number = opts.notes?.numbers.get(node.id);
        if (!number || !opts.notes) out.push(node.raw);
        else {
          const anchor = opts.notes.anchor(node.id);
          out.push(
            <sup key={key} className="cv-fnref">
              <button
                type="button"
                aria-describedby={anchor}
                onClick={() => scrollNote(document.getElementById(anchor))}
              >
                {number}
              </button>
            </sup>,
          );
        }
        break;
      }
    }
  }
  return out;
}

// Native smooth scroll can paint one queued compositor step after cancellation. Transcript
// footnotes use the shared runner so manual input stops them before the next painted frame.
// A note inside its own scrolling panel (a capped tool result) is first brought into view
// there, at once, as scrollIntoView would; then the transcript rides to it.
function scrollNote(note: HTMLElement | null) {
  if (!note) return;
  const node = note.closest<HTMLElement>(".acpmux-scroll");
  if (!node) return note.scrollIntoView({ block: "nearest", behavior: noteScroll() });
  for (let inner = note.parentElement; inner && inner !== node; inner = inner.parentElement) {
    if (inner.scrollHeight <= inner.clientHeight) continue;
    const overflow = inner.ownerDocument.defaultView?.getComputedStyle(inner).overflowY;
    if (overflow !== "auto" && overflow !== "scroll") continue;
    inner.scrollTop = revealedTop(note, inner);
  }
  const target = () => revealedTop(note, node);
  animateScroll(
    node,
    target,
    noteScroll() === "auto" ? 0 : jumpDuration(target() - node.scrollTop),
    JUMP_CURVE,
    undefined,
    undefined,
    { explicit: true },
  );
}

/// Where `scroller` shows `note` by scrollIntoView's "nearest" rule, inside its scroll range.
function revealedTop(note: HTMLElement, scroller: HTMLElement): number {
  const end = scroller.scrollHeight - scroller.clientHeight;
  return Math.max(0, Math.min(end, scroller.scrollTop + nearest(note, scroller)));
}

/// How far `scroller` must move to show `note`, by scrollIntoView's "nearest" rule.
function nearest(note: HTMLElement, scroller: HTMLElement): number {
  const box = note.getBoundingClientRect();
  const top = scroller.getBoundingClientRect().top + scroller.clientTop;
  const paddingBottom =
    Number.parseFloat(scroller.ownerDocument.defaultView?.getComputedStyle(scroller).scrollPaddingBottom ?? "0") || 0;
  const bottom = top + scroller.clientHeight - paddingBottom;
  const visibleHeight = Math.max(0, bottom - top);
  const above = box.top < top;
  const below = box.bottom > bottom;
  if (above && below) return 0;
  if (above) return box.height <= visibleHeight ? box.top - top : box.bottom - bottom;
  if (below) return box.height <= visibleHeight ? box.bottom - bottom : box.top - top;
  return 0;
}

/// How a footnote reference scrolls to its note: a glide, or with cmux's animations off
/// (ui.animations) or the system's Reduce Motion, in one frame, as Jump to latest does (hq#3581).
function noteScroll(): ScrollBehavior {
  const reduce = isAgentMotionOff() || globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches;
  return reduce ? "auto" : "smooth";
}
