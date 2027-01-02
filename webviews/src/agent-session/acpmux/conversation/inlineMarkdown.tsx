import { prefersReducedMotion } from "../../../ui/mediaQuery";
import { isPageHidden } from "../../../ui/visibleInterval";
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
import { capDataUrls, linkKind, INLINE_RE } from "./markdownModel";
import { ArxivMark, GitHubMark, Globe } from "./icons";
import { FileKindIcon } from "../chips/FileKindIcon";
import { NeedsYouMark } from "../needsYou/NeedsYouMark";
import { proseText } from "./proseText";
import {
  hasInlineSyntax,
  needsCodeSpanStandIns,
  PROSE_CODEX,
  PROSE_INLINE_SYNTAX,
  PROSE_ONLY_MASK,
  scanProseFlags,
} from "./proseScan";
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
  /** Whether a bare `#N` rendered outside a transcript (`ReferenceScopeContext === null`) may fall
   *  back to `githubRepository` (default true). Off when `githubRepository` was guessed from prose
   *  (`mentionedRepository`) rather than a real folder remote. */
  allowBareFallback?: boolean;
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
function isEscaped(source: string, index: number): boolean {
  let slashes = 0;
  for (let i = index - 1; i >= 0 && source[i] === "\\"; i--) slashes++;
  return slashes % 2 === 1;
}

const EMPTY_CODE_SPANS: ReturnType<typeof codeSpans> = [];
const EMPTY_INLINE_OPTIONS: InlineOptions = {};
const RESTORE_CODE_RE = /\uE000(\d+)\uE001/g;
const BACKTICK_EXACT_RE = /^`([^`]+)`$/;

function unescapedCodeSpans(source: string): ReturnType<typeof codeSpans> {
  if (!source.includes("`")) return EMPTY_CODE_SPANS;
  if (!source.includes("\\")) return codeSpans(source);
  const out: ReturnType<typeof codeSpans> = [];
  let at = 0;
  while (at < source.length) {
    const tick = source.indexOf("`", at);
    if (tick < 0) break;
    if (isEscaped(source, tick)) {
      at = tick + 1;
      continue;
    }
    let open = tick;
    while (source[open] === "`") open++;
    const run = open - tick;
    const closer = "`".repeat(run);
    let from = open;
    let found = -1;
    while (from < source.length) {
      const next = source.indexOf(closer, from);
      if (next < 0) break;
      let stop = next;
      while (source[stop] === "`") stop++;
      if (stop - next === run && source[next - 1] !== "`") {
        found = next;
        break;
      }
      from = stop;
    }
    if (found >= 0) {
      out.push({ start: tick, end: found + run, inner: [open, found], run });
      at = found + run;
    } else {
      at = open;
    }
  }
  return out;
}

function keepCodeSpans(source: string, commonmark = false): { text: string; codes: string[] } | undefined {
  const spans = commonmark ? codeSpans(source) : unescapedCodeSpans(source);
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
  if (!opts.codes || raw.length < 3 || raw.charCodeAt(0) !== 0xe000 || raw.charCodeAt(raw.length - 1) !== 0xe001) {
    return raw;
  }
  let idx = 0;
  for (let i = 1; i < raw.length - 1; i += 1) {
    const digit = raw.charCodeAt(i) - 48;
    if (digit < 0 || digit > 9) return raw;
    idx = idx * 10 + digit;
  }
  return opts.codes[idx] ?? raw;
}

/// Restore any code-span stand-ins (`keepCodeSpans`) inside plain text that bypasses `renderInline`
/// (image `alt` attributes, session chip labels, math source).
export function restoreCodes(source: string, opts: InlineOptions): string {
  const codes = opts.codes;
  if (!codes || !source.includes("\uE000")) return source;
  return source.replace(RESTORE_CODE_RE, (raw, index) => codes[Number(index)] ?? raw);
}

const NO_FOLDERS: readonly string[] = [];
/// The one folder a relative code path is looked up in: the session's own (the host resolves it).
const SESSION_FOLDER: readonly string[] = [""];

/// A link label that only repeats the link's own path (`[file:///a/b.html](file:///a/b.html)`,
/// also in code): the chip names the file, as a bare path's chip does.
/// A label with another line (`[a.ts:8](a.ts:9)`) keeps its own words.
function repeatsPath(label: string, href: string, path: string, opts: InlineOptions): boolean {
  const trimmed = label.trim();
  const code = BACKTICK_EXACT_RE.exec(trimmed);
  const text = code ? keptCode(code[1]!, opts) : trimmed;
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
// Private re-entrant copy of `INLINE_RE` driven via save/restore `lastIndex` to avoid
// `matchAll` RegExp cloning and iterator allocation while remaining safe across recursion.
const INLINE_EXEC_RE = new RegExp(INLINE_RE.source, INLINE_RE.flags);

// Keep code, emphasis and links in the same left-to-right scan. In particular,
// a directive inside a code sample must never become an interactive chip.
export const CODEX_DIRECTIVE =
  /(?<![\\:])(?:::browser-complete\{[ \t]*title=(?<browserTitle>"(?:[^"\\\r\n]|\\.)*")[ \t]*\}|:codex-file-citation\{[ \t]*path=(?<citationPath>"(?:[^"\\\r\n]|\\.)*")(?:[ \t]+purpose="(?:input|output)")?[ \t]*\})/g;
const CODEX_EXEC_RE = new RegExp(INLINE_RE.source + "|" + CODEX_DIRECTIVE.source, INLINE_RE.flags);

function codexDirective(match: RegExpExecArray, opts: InlineOptions, key: number): ReactNode {
  const raw = restoreCodes(match[0], opts);
  if (opts.insideLink) return raw;
  const title = match.groups?.browserTitle;
  try {
    // A saved span can contain JSON escapes that still need decoding.
    const value: unknown = JSON.parse(restoreCodes(title ?? match.groups?.citationPath ?? "", opts));
    if (typeof value !== "string" || !value.trim()) return raw;
    if (title) return <output key={key}>{value}</output>;
    // File citations name local paths, never URL targets. Keep malformed or
    // ambiguous names literal. PathChip uses the host's normal open checks.
    if (
      value !== value.trim() ||
      /[\\:\p{Cc}]/u.test(value) ||
      value.split("/").includes("..") ||
      linkPath(value) !== value
    )
      return raw;
    return <PathChip key={key} path={value} />;
  } catch {
    return raw;
  }
}
const DATA_REF_THRESHOLD = 4096;

function isPlainProse(flags: number, opts: InlineOptions): boolean {
  return (
    (flags & PROSE_ONLY_MASK) === 0 &&
    !opts.tools &&
    !opts.claims?.length &&
    !opts.started?.mentions.length &&
    !opts.skills?.size &&
    !opts.helpers?.targets.length
  );
}

function pushProseSlice(out: ReactNode[], slice: string, keyIndex: number, opts: InlineOptions): void {
  const sliceFlags = scanProseFlags(slice);
  if (isPlainProse(sliceFlags, opts)) {
    out.push(slice);
    return;
  }
  const nodes = proseText(slice, `t${keyIndex}`, opts, sliceFlags);
  for (let i = 0; i < nodes.length; i += 1) out.push(nodes[i]);
}

function renderInlineNested(inner: string, opts: InlineOptions, proseClean: boolean): ReactNode[] {
  if (!inner) return [];
  if (proseClean && !hasInlineSyntax(inner)) return [inner];
  return renderInline(inner, opts);
}

/** Render inline Markdown (code, bold, italic, strikethrough, links, line breaks). */
export function renderInline(source: string, outer: InlineOptions = EMPTY_INLINE_OPTIONS): ReactNode[] {
  if (!source) return [];
  const flags = scanProseFlags(source);
  const plainProse = isPlainProse(flags, outer);
  if ((flags & PROSE_INLINE_SYNTAX) === 0) {
    return plainProse ? [source] : proseText(source, "t0", outer, flags);
  }
  const kept =
    !outer.codes && needsCodeSpanStandIns(source, flags) ? keepCodeSpans(source, outer.commonmark === true) : undefined;
  const rawText = kept ? kept.text : source;
  let text = rawText;
  let refs: string[] | undefined;
  if (rawText.length > DATA_REF_THRESHOLD) {
    refs = [];
    text = capDataUrls(rawText, refs);
  }
  const withCodes = kept ? { ...outer, codes: kept.codes } : outer;
  const opts = refs && refs.length ? { ...withCodes, dataRefs: refs } : withCodes;
  const proseClean = plainProse && !kept && !refs?.length;
  const out: ReactNode[] = [];
  let last = 0;
  let k = 0;
  let searchFrom = 0;
  const inline = flags & PROSE_CODEX ? CODEX_EXEC_RE : INLINE_EXEC_RE;
  while (true) {
    inline.lastIndex = searchFrom;
    const m = inline.exec(text);
    if (!m) break;
    const matchIndex = m.index;
    const t = m[0];
    searchFrom = inline.lastIndex;
    if (matchIndex > last) {
      const slice = text.slice(last, matchIndex);
      if (proseClean) {
        out.push(slice);
        k += 1;
      } else {
        pushProseSlice(out, slice, k++, opts);
      }
    }
    if (t.startsWith(":")) {
      out.push(codexDirective(m, opts, k++));
    } else if (m[1]) {
      const inner = opts.codes ? keptCode(t.slice(1, -1), opts) : t.slice(1, -1);
      const mentions = opts.started?.mentions;
      let named: NonNullable<InlineOptions["started"]>["mentions"][number] | undefined;
      if (mentions) {
        for (let mIdx = 0; mIdx < mentions.length; mIdx += 1) {
          const candidate = mentions[mIdx]!;
          if (candidate.text === inner) {
            named = candidate;
            break;
          }
        }
      }
      // An annotation marker the agent put in code still reads as "Annotation N" (annotations/AnnotationRef.tsx).
      const directive =
        !opts.insideLink && inner.charCodeAt(0) === 58 && inner.startsWith(":cmux-annotation{")
          ? DIRECTIVE_EXACT_RE.exec(inner)
          : null;
      const helperCode = !opts.insideLink && opts.helpers ? helperCodeTarget(inner, opts.helpers) : undefined;
      if (directive) out.push(<AnnotationRef key={k++} index={Number(directive[1])} id={directive[2] || undefined} />);
      else if (named)
        out.push(<StartedSessionChip key={k++} mention={named} text={named.text} onOpen={opts.started!.open} />);
      else if (helperCode)
        out.push(
          <HelperLinkChip key={k++} helper={helperCode}>
            {inner.trim()}
          </HelperLinkChip>,
        );
      else if (opts.insideLink) {
        // Inside a link's label a code span stays code: the link's chip is the only chip.
        out.push(
          <code key={k++} className="cv-code">
            <CodeBroken text={inner} />
          </code>,
        );
      } else {
        const hasSlash = inner.includes("/");
        const path = hasSlash ? codePath(inner) : undefined;
        // An agent link or a `HOST/NAME` (sessionRefs.ts): a link to the session when it is the
        // reader's (Leo, 2026-11-03: "these links aren't clickable"); a name stays code until then.
        const ref = path || !hasSlash ? undefined : agentRef(inner);
        // A provider's file id in code is still one nobody here can open (chips/paths.ts).
        const foreign = path || ref || (!hasSlash && !inner.includes("libfile_")) ? undefined : foreignFileId(inner);
        const relative = path || ref || foreign || !hasSlash ? undefined : relativeCodePath(inner);
        if (foreign) out.push(<ForeignFileRef key={k++} id={foreign} />);
        else if (path)
          out.push(
            <PathChip key={k++} path={path} line={lineOf(inner)} written={inner} label={lineLabel(path, inner)} />,
          );
        else {
          const code = (
            <code key={k++} className="cv-code">
              <CodeBroken text={inner} />
            </code>
          );
          if (ref) out.push(<SessionRefCode key={k++} text={inner} agentRef={ref} fallback={code} />);
          else if (relative)
            // A path from the session's folder (`outputs/lab/a.html`): its chip when the host finds it.
            out.push(<SiblingFileChip key={k++} name={relative} folders={SESSION_FOLDER} fallback={code} />);
          else if (isBareFileName(inner))
            // A file name with no folder: its chip when it is in a folder the reply names.
            out.push(<SiblingFileChip key={k++} name={inner} fallback={code} />);
          else out.push(code);
        }
      }
    } else if (m[2]) out.push(<strong key={k++}>{renderInlineNested(t.slice(2, -2), opts, proseClean)}</strong>);
    else if (m[3]) out.push(<del key={k++}>{renderInlineNested(t.slice(2, -2), opts, proseClean)}</del>);
    else if (m[4]) out.push(<em key={k++}>{renderInlineNested(t.slice(1, -1), opts, proseClean)}</em>);
    else if (m[5]?.startsWith("!")) out.push(<InlineImage key={k++} source={t} opts={opts} />);
    else if (m[5]) {
      const lm = t.match(/^\[([^\]]+)\]\((.+)\)$/)!;
      const href = safeHref(lm[2]);
      // A local path is a path chip; a link the pane will not open draws as its text; a web
      // link is a chip with its site's mark (chips/LinkChips.tsx).
      const path = linkPath(lm[2]);
      const labelOpts = {
        ...opts,
        githubRepository: undefined,
        linkGithubReferences: false,
        started: undefined,
        helpers: undefined,
        claims: undefined,
      };
      // A link to a session (`cmux://session/<id>`) the open chat started opens that chat.
      const linked = /^[a-z][\w+.-]*:\/\/session\/([\w-]+)$/i.exec(lm[2])?.[1];
      const named = linked ? opts.started?.mentions.find((mention) => mention.sessionId === linked) : undefined;
      // An explicit `conversation://<id>` link resolves to a matching child helper/subagent or session.
      const convId = href ? undefined : conversationHrefId(lm[2]);
      const convHelper = convId
        ? (opts.helpers?.resolveConversation?.(convId) ?? opts.helpers?.resolve(convId, { exactAnyLength: true }))
        : undefined;
      const app = href ? undefined : appHref(lm[2]);
      // An agent pointing at an open ask (`cmux://needs-you/<permissionId>`, needsYou/links.ts):
      // a chip that opens the header's Needs you list on it, so the ask is never restated. With the
      // list off (not installed from the App Store) it draws as its text, like a link the pane will not open.
      const ask = href ? undefined : needsYouTarget(lm[2]);
      if (ask && needsYouListOff()) out.push(<Fragment key={k++}>{linkLabel(lm[1], labelOpts)}</Fragment>);
      else if (ask)
        out.push(
          <button key={k++} type="button" className="cv-link is-needs-you" onClick={() => openNeedsYou(ask)}>
            <NeedsYouMark size={12} />
            {linkLabel(lm[1], labelOpts)}
          </button>,
        );
      else if (named)
        out.push(
          <StartedSessionChip key={k++} mention={named} text={restoreCodes(lm[1], opts)} onOpen={opts.started!.open} />,
        );
      else if (convHelper)
        out.push(
          <HelperLinkChip key={k++} helper={convHelper} written={restoreCodes(lm[1], opts)}>
            {linkLabel(lm[1], labelOpts)}
          </HelperLinkChip>,
        );
      else if (path)
        out.push(
          <PathChip
            key={k++}
            path={path}
            line={lineOf(lm[2])}
            label={repeatsPath(lm[1], lm[2], path, opts) ? lineLabel(path, lm[2]) : linkLabel(lm[1], labelOpts)}
          />,
        );
      else if (app) {
        // A cmux app link: a plain anchor, so the click takes the host's link path (opened in the app).
        // One that names a chat or a place the page knows draws as its chip, with the author's label
        // (chips/CmuxLinkChip.tsx), as a bare link does (review of #38166).
        const label = linkLabel(lm[1], labelOpts);
        const anchor = (
          <a className="cv-link is-app" href={app}>
            {label}
          </a>
        );
        out.push(
          cmuxLinkTarget(app) ? (
            <CmuxLinkChip key={k++} href={app} label={label} fallback={anchor} />
          ) : (
            <Fragment key={k++}>{anchor}</Fragment>
          ),
        );
      }
      // A template (`${variant}.png`) names no file: its text.
      else if (!href && isTemplatePath(lm[2])) out.push(<Fragment key={k++}>{linkLabel(lm[1], labelOpts)}</Fragment>);
      else if (linkKind(lm[2]) === "file")
        out.push(
          <span key={k++} className="cv-link is-file">
            {(opts.linkIcon ?? linkIcon)(lm[2])}
            {linkLabel(lm[1], labelOpts)}
          </span>,
        );
      else if (!href) out.push(<Fragment key={k++}>{linkLabel(lm[1], labelOpts)}</Fragment>);
      else {
        // A label that is the address itself draws as a bare address does (`owner/repo#12`).
        const label = lm[1].trim() === lm[2] ? (githubRefLabel(href) ?? lm[1].trim()) : linkLabel(lm[1], labelOpts);
        const chip = (
          <UrlChip href={href} icon={linkKind(href) === "web" ? undefined : (opts.linkIcon ?? linkIcon)(href)}>
            {label}
          </UrlChip>
        );
        // cmux.com's agent link: the chat it names, with the author's label, once the page knows it.
        out.push(
          href.includes("/deeplink/") && cmuxLinkTarget(href) ? (
            <CmuxLinkChip key={k++} href={href} label={label} fallback={chip} />
          ) : (
            <Fragment key={k++}>{chip}</Fragment>
          ),
        );
      }
    } else if (m[6]) out.push(<br key={k++} />);
    else if (m[7]) out.push(<MathInline key={k++} tex={restoreCodes(t.slice(2, -2).trim(), opts)} display />);
    else if (m[8])
      out.push(
        <MathInline key={k++} tex={restoreCodes(t.startsWith("\\(") ? t.slice(2, -2).trim() : t.slice(1, -1), opts)} />,
      );
    else if (m[9]) out.push(t.slice(1));
    else if (m[10]) {
      const id = t.slice(2, -1);
      const number = opts.notes?.numbers.get(id);
      if (!number || !opts.notes) out.push(t);
      else {
        const anchor = opts.notes.anchor(id);
        out.push(
          <sup key={k++} className="cv-fnref">
            <button type="button" aria-describedby={anchor} onClick={() => scrollNote(document.getElementById(anchor))}>
              {number}
            </button>
          </sup>,
        );
      }
    }
    last = matchIndex + t.length;
  }
  if (last < text.length) {
    const tail = text.slice(last);
    if (proseClean) out.push(tail);
    else pushProseSlice(out, tail, k++, opts);
  }
  return out;
}

// Native smooth scroll can paint one queued compositor step after cancellation. Transcript
// footnotes use the shared runner so manual input stops them before the next painted frame.
// A note inside its own scrolling panel (a capped tool result) is first brought into view
// there, at once, as scrollIntoView would; then the transcript rides to it.
function scrollNote(note: HTMLElement | null) {
  if (!note || isPageHidden(note.ownerDocument)) return;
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
  const reduce = isAgentMotionOff() || prefersReducedMotion();
  return reduce ? "auto" : "smooth";
}
