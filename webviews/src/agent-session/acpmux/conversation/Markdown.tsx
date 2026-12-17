import { BlockTail, InlineTail } from "./InlineTail";
// Ported from the agent-pane reference prototype (src/conversation/Markdown.tsx).
// A small GFM-subset Markdown renderer for assistant messages. It produces the same
// DOM shape for every transcript: headings, paragraphs (single newlines are line
// breaks), nested ordered/bullet/task lists, blockquotes, rules, aligned tables, fenced
// code blocks rendered by @pierre/diffs (see CodeBlock.tsx), vega-lite charts (DiagramBlock.tsx), live
// ```cmux-render pages (RenderCard.tsx), and `$…$`, `$$…$$`, `\(…\)`
// and `\[…\]` math typeset by KaTeX (see Math.tsx).
import { dominantRepository } from "./bareReferences";
import { repositoryNamesVersion, subscribeRepositoryNames } from "../../../githubReferences";
import {
  Fragment,
  memo,
  useId,
  useMemo,
  useRef,
  type CSSProperties,
  type ReactNode,
  useLayoutEffect,
  useSyncExternalStore,
} from "react";

import { CodeBlock } from "./CodeBlock";
import { InlinePreview } from "./InlinePreview";
import { inlinePreviewKind } from "./previewDocument";
import { TableBlock } from "./TableBlock";
import { DiagramBlock } from "./DiagramBlock";
import { RenderCard } from "./RenderCard";
import { isChart } from "./diagramBlockModel";
import { renderFence } from "./renderCall";
import { TourBlock } from "../repoTour/TourBlock";
import { isTourFence } from "../repoTour/tourBlockModel";
import { CompareButton, RemoteMedia } from "../chips/ReplyMedia";
import { isRemoteMedia } from "../chips/replyMediaModel";
import { CodeHandoff, PlainCode } from "./StreamingCode";
import { MathDisplay } from "./Math";
import type { Reveal } from "./revealedMarkdownModel";
import { installSelectionCopy } from "./selectionCopy";

import { IncrementalMarkdown, type KeyedBlock } from "./incrementalMarkdown";
import { ReplyFoldersContext, replyFolders } from "../chips/replyFolders";

import "../../../markdown-task-checkbox.css";
import { TaskCheckbox } from "../../../ui/TaskCheckbox";
import { imageOnlyItems, proseImages, videoPair, type ThumbItem } from "./inlineMedia";
import { acpmuxPerf } from "../perf";
import { useStartedMentions } from "../started/startedSessionCardModel";
import { entranceAllowed } from "../../shared/pageReveal";
import { watchStalledEntrances } from "./entranceClock";

import { type MdBlock, parseMarkdown, footnoteOrder, MAX_REPLY_DATA_URLS, dataUrlsOverBudget } from "./markdownModel";
import { ReplyScan } from "./replyScan";
import { type InlineOptions, renderInline } from "./inlineMarkdown";
import { InlineImage } from "./InlineImage";

/// A long list number (`1000.`) widens its items' indent so it never draws over their text; a
/// number of one or two digits keeps the list's usual indent.
function listNumberStyle(block: { ordered: boolean; start: number; items: unknown[] }): CSSProperties | undefined {
  if (!block.ordered) return undefined;
  const digits = String(block.start + block.items.length - 1).length;
  return digits > 2 ? ({ "--cv-ol-digits": digits } as CSSProperties) : undefined;
}

/// Thumbnails of `items` (inlineMedia.ts): one alone, or a row where each has the same share of
/// the width, so a before/after pair sits side by side, captioned by its label or alt text.
/// A written label (`Before:`) is always its caption; an alt text is one only in a row.
/// A paragraph of only two videos (a before/after pair) also offers Compare; two clips merely named in a
/// sentence do not: both on one clock (VideoPlayback.tsx).
function Thumbs({ items, opts, compare = false }: { items: ThumbItem[]; opts: InlineOptions; compare?: boolean }) {
  const row = items.length > 1;
  const pair = compare ? videoPair(items) : undefined;
  return (
    <span className={`cv-thumbs${row ? " is-row" : ""}`} data-count={items.length}>
      {items.map((item, index) => {
        const caption = item.label ?? (row ? item.alt : "");
        return (
          <span key={index} className="cv-thumbs__item">
            <InlineImage source={`![${item.alt}](${item.src})`} opts={opts} />
            {caption && <span className="cv-thumbs__caption">{caption}</span>}
          </span>
        );
      })}
      {pair && <CompareButton items={pair} />}
    </span>
  );
}

/* ---------------- Blocks ---------------- */

function Block({
  block,
  opts,
  depth,
  enter = false,
  code = "final",
  tail,
  trailing,
  artifactIdentity,
  artifactRevision,
}: {
  block: MdBlock;
  opts: InlineOptions;
  depth: number;
  /** The block appeared while the reply streams: it enters with the shared motion (`.cv-enter`). */
  enter?: boolean;
  /** A code block's stage: still open (plain lines), closed while streaming (highlighted once,
   * faded in), or drawn finished (highlighted). */
  code?: "open" | "handoff" | "final" | "plain";
  /** The reply's newest characters, which fade in at the end of this, its last block. */
  tail?: FreshTail;
  trailing?: ReactNode;
  artifactIdentity?: string;
  artifactRevision?: number;
}): ReactNode {
  const motion = enter ? " cv-enter" : "";
  const inline = (text: string) => (
    <InlineTail trailing={trailing}>{tail ? renderFresh(text, tail, opts) : renderInline(text, opts)}</InlineTail>
  );
  switch (block.type) {
    case "heading": {
      // h5 and h6 draw as h4, the smallest heading the column has.
      const H = `h${block.level}` as "h1";
      return <H className={`cv-h cv-h${Math.min(block.level, 4)}${motion}`}>{inline(block.text)}</H>;
    }
    case "paragraph": {
      // A web video link alone on its line plays in place (ReplyMedia); in a sentence it stays a link.
      const link = block.text.trim();
      if (!tail && !/\s/.test(link) && isRemoteMedia(link))
        return (
          <p className={`cv-p${motion}`}>
            <InlineTail trailing={trailing}>
              <RemoteMedia url={link} alt="" fallback={renderInline(block.text, opts)} />
            </InlineTail>
          </p>
        );
      // Only images (a before/after pair, a screenshot alone on its line): a row of thumbnails, once
      // the paragraph has finished arriving (a half-written line may still turn into prose).
      const images = tail ? undefined : shownMedia(imageOnlyItems(block.text), opts, true);
      if (images)
        return (
          <p className={`cv-p cv-p--images${motion}`}>
            <InlineTail trailing={trailing}>
              <Thumbs items={images} opts={opts} compare />
            </InlineTail>
          </p>
        );
      // An image path in a sentence stays its chip there; its thumbnail draws under the paragraph,
      // once the paragraph has finished arriving.
      const named = tail ? [] : (shownMedia(proseImages(block.text), opts) ?? []);
      return (
        <>
          <p className={`cv-p${motion}`}>{inline(block.text)}</p>
          {named.length > 0 && (
            <p className={`cv-p cv-p--images${motion}`}>
              <Thumbs items={named} opts={opts} />
            </p>
          )}
        </>
      );
    }
    case "hr":
      return (
        <BlockTail trailing={trailing}>
          <hr className={`cv-hr${motion}`} />
        </BlockTail>
      );
    case "blockquote":
      return (
        <blockquote className={`cv-quote${motion}`}>
          <Blocks
            blocks={block.children}
            opts={quoted(opts)}
            depth={depth}
            plain={code === "plain"}
            trailing={trailing}
            artifactIdentity={artifactIdentity ? `${artifactIdentity}.q` : undefined}
            artifactRevision={artifactRevision}
          />
        </blockquote>
      );
    case "list": {
      const L = block.ordered ? "ol" : "ul";
      const tasks = block.items.every((it) => it.task);
      const numbers = listNumberStyle(block);
      const lastIndex = block.items.length - 1;
      const plain = code === "plain";
      return (
        <L
          className={`cv-list ${block.ordered ? "cv-ol" : "cv-ul"}${tasks ? " cv-tasks" : ""}${motion}`}
          data-depth={depth}
          start={block.ordered && block.start !== 1 ? block.start : undefined}
          style={numbers}
          data-wide-numbers={numbers ? "" : undefined}
        >
          {block.items.map((it, i) => {
            const isLast = i === lastIndex;
            return (
              <MemoListItem
                key={i}
                item={it}
                index={i}
                ordered={block.ordered}
                start={block.start}
                depth={depth}
                opts={opts}
                plain={plain}
                tail={isLast && !it.children.length ? tail : undefined}
                streamingLast={Boolean(tail) && isLast}
                trailing={isLast ? trailing : undefined}
                artifactIdentity={artifactIdentity && it.children.length > 0 ? `${artifactIdentity}.i${i}` : undefined}
                artifactRevision={it.children.length > 0 ? artifactRevision : undefined}
              />
            );
          })}
        </L>
      );
    }
    case "table":
      return (
        <BlockTail trailing={trailing}>
          <TableBlock table={block} cell={tableCellRenderer(opts)} className={motion} />
        </BlockTail>
      );
    case "code": {
      // A repo tour (repoTour/): a ```cmux-tour fence is its card, a pending line while it streams,
      // never the streaming code it would otherwise draw as.
      if (code !== "plain" && isTourFence(block.lang, block.code, block.open === true))
        return (
          <BlockTail trailing={trailing}>
            <TourBlock lang={block.lang} code={block.code} open={block.open === true} />
          </BlockTail>
        );
      if (code === "open")
        return (
          <PlainCode
            code={block.code}
            lang={block.lang}
            actions={trailing}
            artifactIdentity={artifactIdentity}
            artifactRevision={artifactRevision}
            open
          />
        );
      if (code === "plain")
        return (
          <PlainCode
            code={block.code}
            lang={block.lang}
            actions={trailing}
            artifactIdentity={artifactIdentity}
            artifactRevision={artifactRevision}
          />
        );
      // A diagram draws once its fence closes; a Mermaid source still streaming stays code.
      if (isChart(block.lang, block.code) && !(block.open && block.lang.toLowerCase() === "mermaid"))
        return <DiagramBlock lang={block.lang} code={block.code} actions={trailing} />;
      // A closed ```cmux-render fence gets the same card and execution policy as a render call.
      const render = !block.open ? renderFence(block.lang, block.code) : undefined;
      if (render) return <RenderCard call={render} actions={trailing} />;
      // A closed ```html or ```svg fence draws as its document in a sandboxed frame (InlinePreview.tsx);
      // an open one stayed plain code above, so nothing renders mid-stream.
      const preview = block.open ? undefined : inlinePreviewKind(block.lang, block.code);
      if (preview)
        return (
          <InlinePreview
            key={block.code}
            kind={preview}
            code={block.code}
            lang={block.lang}
            actions={trailing}
            artifactIdentity={artifactIdentity}
            artifactRevision={artifactRevision}
          />
        );
      if (code === "handoff")
        return (
          <CodeHandoff
            code={block.code}
            lang={block.lang}
            actions={trailing}
            artifactIdentity={artifactIdentity}
            artifactRevision={artifactRevision}
          />
        );
      return (
        <CodeBlock
          code={block.code}
          lang={block.lang}
          open={block.open}
          actions={trailing}
          artifactIdentity={artifactIdentity}
          artifactRevision={artifactRevision}
        />
      );
    }
    case "math":
      return (
        <BlockTail trailing={trailing}>
          <MathDisplay tex={block.tex} />
        </BlockTail>
      );
    case "footnote": {
      const number = opts.notes?.numbers.get(block.id);
      return (
        <li id={opts.notes?.anchor(block.id)} className="cv-footnote" value={number}>
          {inline(block.text)}
        </li>
      );
    }
  }
}

/// The images and videos a block draws. A sent prompt (`thumbnails: false`) draws no image thumbnails, as
/// the images it sent show above its bubble (UserBubble.tsx), but a web video it links has no other place
/// to play, so it plays as a reply's does (Lawrence, 2026-12-04: every place a chat names a video). `whole`
/// (a paragraph of only media) keeps the row only when every item is such a video, else it reads as prose.
function shownMedia(items: ThumbItem[] | undefined, opts: InlineOptions, whole = false): ThumbItem[] | undefined {
  if (!items || opts.thumbnails !== false) return items;
  const videos = items.filter((item) => isRemoteMedia(item.src));
  if (whole) return videos.length && videos.length === items.length ? videos : undefined;
  return videos;
}

/// A list item's image paths, as thumbnails under its text (a last item still arriving has none yet).
function ItemThumbs({ text, opts, streaming }: { text: string; opts: InlineOptions; streaming: boolean }) {
  const named = streaming ? [] : (shownMedia(proseImages(text), opts) ?? []);
  return named.length ? (
    <span className="cv-li__images">
      <Thumbs items={named} opts={opts} />
    </span>
  ) : null;
}

/// Nested blocks (a quote's, a list item's). `plain` keeps the outer Markdown's plain fences
/// (`plainCode`) inside them too: no diagram or render card at any depth.
/// A quote's options: the same object for the same `opts`, so its memoized blocks stay drawn.
const quotedOptions = new WeakMap<InlineOptions, InlineOptions>();
function quoted(opts: InlineOptions): InlineOptions {
  if (opts.linkBareReferences === false) return opts;
  let kept = quotedOptions.get(opts);
  if (!kept) quotedOptions.set(opts, (kept = { ...opts, linkBareReferences: false }));
  return kept;
}

const tableCellRenderers = new WeakMap<InlineOptions, (text: string) => ReactNode>();
function tableCellRenderer(opts: InlineOptions): (text: string) => ReactNode {
  let fn = tableCellRenderers.get(opts);
  if (!fn) {
    fn = (text: string) => renderInline(text, opts);
    tableCellRenderers.set(opts, fn);
  }
  return fn;
}

const MemoListItem = memo(function MemoListItem({
  item,
  index,
  ordered,
  start,
  depth,
  opts,
  plain,
  tail,
  streamingLast,
  trailing,
  artifactIdentity,
  artifactRevision,
}: {
  item: Extract<MdBlock, { type: "list" }>["items"][number];
  index: number;
  ordered: boolean;
  start: number;
  depth: number;
  opts: InlineOptions;
  plain: boolean;
  tail?: FreshTail;
  streamingLast: boolean;
  trailing?: ReactNode;
  artifactIdentity?: string;
  artifactRevision?: number;
}) {
  return (
    <li className={item.task ? "cv-task" : undefined}>
      {ordered && <span className="cv-li__num">{start + index}.</span>}
      {!ordered && !item.task && <span className={`cv-li__bullet cv-li__bullet--${depth % 3}`} />}
      {item.task && <TaskCheckbox checked={Boolean(item.checked)} className="cv-checkbox" />}
      <span className="cv-li__text">{tail ? renderFresh(item.text, tail, opts) : renderInline(item.text, opts)}</span>
      <ItemThumbs text={item.text} opts={opts} streaming={streamingLast} />
      {item.children.length > 0 && (
        <Blocks
          blocks={item.children}
          opts={opts}
          depth={depth + 1}
          plain={plain}
          trailing={trailing}
          artifactIdentity={artifactIdentity}
          artifactRevision={artifactRevision}
        />
      )}
    </li>
  );
});

function Blocks({
  blocks,
  opts,
  depth,
  plain = false,
  trailing,
  artifactIdentity,
  artifactRevision,
}: {
  blocks: MdBlock[];
  opts: InlineOptions;
  depth: number;
  plain?: boolean;
  trailing?: ReactNode;
  artifactIdentity?: string;
  artifactRevision?: number;
}) {
  return (
    <>
      {blocks.map((b, i) => (
        <Fragment key={i}>
          <Block
            block={b}
            opts={opts}
            depth={depth}
            code={plain ? "plain" : undefined}
            trailing={i === blocks.length - 1 ? trailing : undefined}
            artifactIdentity={artifactIdentity ? `${artifactIdentity}.${i}` : undefined}
            artifactRevision={artifactRevision}
          />
        </Fragment>
      ))}
    </>
  );
}

/// The newest revealed text of a streaming reply: its steps and the source suffix they cover.
export type FreshTail = { steps: Reveal[]; text: string; now: number };

/// The characters that can open or close inline Markdown (or break the line) in a fresh suffix.
const FRESH_SYNTAX = /[*`_~[\]()$\\\n]/;

/// Whether plain text appended to `prefix` draws as `prefix`'s own drawing followed by that text:
/// nothing in `prefix` is left open for the text to join (an unpaired `**`, `` ` ``, `$` or `[`, a
/// link's `](` with no `)` yet, or a trailing backslash). A plain `(` opens nothing, so text inside
/// parentheses still fades. Conservative: an odd `_` inside a word also says no.
function closedInline(prefix: string): boolean {
  if (prefix.endsWith("\\")) return false;
  const count = (char: string) => prefix.split(char).length - 1;
  const link = prefix.lastIndexOf("](");
  return (
    ["*", "`", "_", "~", "$"].every((char) => count(char) % 2 === 0) &&
    count("[") === count("]") &&
    (link < 0 || prefix.indexOf(")", link) >= 0)
  );
}

/// A fresh span's delay, fixed when the span first draws. A running animation whose delay changes
/// jumps ahead by the change, and `now` moves on every token: rewriting it each render played each
/// fade up to twice as fast, and dirtied every fading span's inline style once a token (StyleRecalc
/// "Inline CSS style declaration was mutated" 2.8 a token in transcript-replay INVALIDATIONS=1).
const freshDelays = new WeakMap<Reveal, { animationDelay: string }>();
function freshDelay(step: Reveal, now: number): { animationDelay: string } {
  let style = freshDelays.get(step);
  if (!style) freshDelays.set(step, (style = { animationDelay: `${-(now - step.born)}ms` }));
  return style;
}

/// `text` with its newest characters in spans that fade in (`.cv-fresh`). Each span keeps its key
/// and a negative animation delay, so a re-render never restarts its fade. Only plain trailing
/// text fades by step: when the newest text has Markdown syntax or a line break in it, the plain
/// words after the last of those still fade, as long as nothing before them is left open; else
/// it draws as usual. Skipping the whole fade on any `(`, `` ` `` or line break left most replies
/// with none (Leo, 2026-11-03: "hey even u have that text fading in! i want that...").
function renderFresh(text: string, tail: FreshTail, opts: InlineOptions): ReactNode[] {
  let fresh = tail.text.trimEnd();
  if (!fresh || !text.endsWith(fresh)) return renderInline(text, opts);
  if (FRESH_SYNTAX.test(fresh)) {
    let last = fresh.length - 1;
    while (last >= 0 && !FRESH_SYNTAX.test(fresh[last]!)) last -= 1;
    fresh = fresh.slice(last + 1);
    const prefix = text.slice(0, text.length - fresh.length);
    if (!fresh.trim() || !closedInline(prefix)) return renderInline(text, opts);
    // A closer at the prefix's end that a following word character (or `:`) would cancel (italic
    // `_x_`/`*x*`, inline math `$x$`, a footnote `[^1]`) would draw for the fade and then flip.
    if (/[*_$\]]$/.test(prefix) && /^[\w:]/.test(fresh)) return renderInline(text, opts);
  }
  const out = renderInline(text.slice(0, text.length - fresh.length), opts);
  let end = fresh.length;
  const spans: ReactNode[] = [];
  for (let index = tail.steps.length - 1; index >= 0 && end > 0; index -= 1) {
    const step = tail.steps[index]!;
    const start = Math.max(0, end - step.count);
    spans.unshift(
      <span key={`f${step.id}`} className="cv-fresh" style={freshDelay(step, tail.now)}>
        {fresh.slice(start, end)}
      </span>,
    );
    end = start;
  }
  if (end > 0) out.push(fresh.slice(0, end));
  return [...out, ...spans];
}

/// A top-level block that renders again only when its parsed block changes: a streaming reply's
/// finished blocks keep their objects (IncrementalMarkdown), so each delta renders only the tail.
/// `closed`: the block lies before the streaming reply's last safe boundary. While measuring
/// (perf.ts), each committed render of a closed block counts as `markdown.closed`, and every one
/// after its first as `markdown.closed.rerender`: a closed block is drawn once, so that one stays 0.
const BlockView = memo(function TopBlock({
  closed = false,
  ...props
}: Parameters<typeof Block>[0] & { closed?: boolean }) {
  const closedRenders = useRef(0);
  useLayoutEffect(() => {
    if (!closed || !acpmuxPerf.enabled) return;
    acpmuxPerf.render("markdown.closed");
    if (closedRenders.current > 0) acpmuxPerf.render("markdown.closed.rerender");
    closedRenders.current += 1;
  });
  return <Block {...props} />;
});

export type MarkdownProps = InlineOptions & {
  /** Markdown source. */
  children: string;
  className?: string;
  trailing?: ReactNode;
  /** The reply is streaming: blocks that appear from now on enter with the shared motion. */
  streaming?: boolean;
  /** The newest revealed steps (RevealedMarkdown), which fade in at the end of the last block. */
  fresh?: Reveal[];
  now?: number;
  /** Fences draw as plain lines, never a highlighted diff card (review comments inside a diff). */
  plainCode?: boolean;
  artifactIdentity?: string;
  artifactRevision?: number;
  /** Epoch timestamp of the message, used to date bare UTC clock times. */
  messageAt?: number;
};

const EMPTY_KEYED_BLOCKS: readonly KeyedBlock[] = [];
const EMPTY_NOTES: readonly { entry: KeyedBlock; index: number }[] = [];
const EMPTY_NODES: ReactNode[] = [];

function noteRank(block: MdBlock, opts: InlineOptions): number {
  return block.type === "footnote" ? (opts.notes?.numbers.get(block.id) ?? Number.MAX_SAFE_INTEGER) : 0;
}

/** Assistant-message Markdown. A growing source (a streaming reply) is parsed incrementally. */
export function Markdown({
  children,
  className = "",
  linkIcon,
  streaming = false,
  fresh,
  now = 0,
  githubRepository,
  plainCode = false,
  artifactIdentity,
  artifactRevision,
  commits,
  thumbnails,
  messageAt,
  trailing,
  skills,
  tools,
  commonmark = false,
  claims,
}: MarkdownProps) {
  // A selection copied out of a message keeps its formatting (selectionCopy.ts); once per page.
  installSelectionCopy();
  const parser = useRef<IncrementalMarkdown | null>(null);
  parser.current ??= new IncrementalMarkdown();
  // A sent prompt (`commonmark`) is whole, never streamed: it parses at once, its code read as send
  // reads it (parseMarkdown `commonmark`), which the streaming boundaries do not follow.
  const whole = useMemo(
    () =>
      commonmark
        ? parseMarkdown(children, { messageAt, commonmark: true }).map((block, index) => ({
            key: String(index),
            block,
          }))
        : undefined,
    [commonmark, children, messageAt],
  );
  if (!whole) {
    acpmuxPerf.timed("markdown.parse", () => parser.current!.advance(children, { streaming, messageAt }));
  }
  const closedBlocks: readonly KeyedBlock[] = whole ? EMPTY_KEYED_BLOCKS : parser.current!.closedBlocks;
  const tailBlocks: readonly KeyedBlock[] = whole ?? parser.current!.tailBlocks;
  const totalBlocks = closedBlocks.length + tailBlocks.length;
  // While streaming, the blocks before the parser's last safe boundary are closed (BlockView).
  const closedCount = streaming && !whole ? closedBlocks.length : 0;
  // Blocks there at the first render (history, a row scrolled into view) never animate.
  const atMount = useRef<Set<string> | null>(null);
  if (atMount.current === null) {
    const keys = new Set<string>();
    for (const entry of closedBlocks) keys.add(entry.key);
    for (const entry of tailBlocks) keys.add(entry.key);
    atMount.current = keys;
  }
  // Blocks first drawn while entrances wait (the page hidden or just shown again).
  const awayBlocks = useRef(new Set<string>());
  // A streaming reply's closed text is read once, as it closes, and only the text after it on each
  // chunk (replyScan.ts), so a chunk costs the same at 200 words and at 20,000.
  const scan = useRef<ReplyScan | null>(null);
  scan.current ??= new ReplyScan();
  const closedEnd = whole ? -1 : parser.current!.closedState.end;
  const generation = whole ? -1 : parser.current!.closedState.generation;
  const scanned = useMemo(
    () =>
      closedEnd < 0
        ? { noteIds: footnoteOrder(children).join(" "), folderKey: replyFolders(children).join("\n") }
        : scan.current!.read(children, { end: closedEnd, generation }),
    [children, closedEnd, generation],
  );
  // Notes are numbered by first reference; the key keeps `opts` (and every memoized block) the
  // same object until a new reference arrives.
  const noteIds = scanned.noteIds;
  // The folders this reply's paths are in, joined so a streaming reply keeps the same value (and
  // its memoized blocks) until a new folder arrives; its bare file names may be files there.
  const folderKey = scanned.folderKey;
  const folders = useMemo(() => (folderKey ? folderKey.split("\n") : []), [folderKey]);
  // The reply's data URL budget; only a reply longer than the budget can pass it.
  const budgetSource = children.length > MAX_REPLY_DATA_URLS ? children : "";
  const overBudget = useMemo(() => dataUrlsOverBudget(budgetSource), [budgetSource]);
  const notePrefix = useId();
  // The repository the message names most, for its bare `#N` (bareReferences.ts rule 7): read
  // once the message is whole, so a streaming chunk reads nothing more.
  const messageRepository = useMemo(
    () => (streaming || !children.includes("#") ? undefined : dominantRepository(children)),
    [streaming, children],
  );
  // This machine's repository names (`hq#12`, githubReferences.ts) may arrive after the message
  // drew: their version is part of `opts`, so a drawn message, history too, links them then.
  const namesVersion = useSyncExternalStore(subscribeRepositoryNames, repositoryNamesVersion, repositoryNamesVersion);
  const startedContext = useStartedMentions();
  const started = startedContext.mentions.length ? startedContext : undefined;
  const opts = useMemo<InlineOptions>(() => {
    const ids = noteIds ? noteIds.split(" ") : [];
    const numbers = new Map(ids.map((id, index) => [id, index + 1]));
    return {
      linkIcon,
      githubRepository,
      ...(messageRepository ? { messageRepository } : {}),
      namesVersion,
      notes: { numbers, anchor: (id) => `${notePrefix}fn-${id}` },
      overBudget,
      ...(started ? { started } : {}),
      ...(commits ? { commits } : {}),
      ...(thumbnails === false ? { thumbnails } : {}),
      ...(skills?.size ? { skills } : {}),
      ...(tools ? { tools } : {}),
      ...(commonmark ? { commonmark } : {}),
      ...(claims?.length ? { claims } : {}),
    };
  }, [
    commits,
    githubRepository,
    messageRepository,
    namesVersion,
    linkIcon,
    noteIds,
    notePrefix,
    overBudget,
    started,
    thumbnails,
    skills,
    tools,
    commonmark,
    claims,
  ]);
  // Fences this reply drew open: they hand over to the highlighted card once, when they close.
  const streamedFences = useRef(new Set<string>());
  // A later token must not invalidate every completed code block's memoized props.
  const artifactRevisions = useRef(new WeakMap<MdBlock, number | undefined>());
  const artifactRevisionRef = useRef(artifactRevision);
  artifactRevisionRef.current = artifactRevision;
  const freshChars = fresh?.reduce((sum, step) => sum + step.count, 0) ?? 0;
  // Only a revealed reply (RevealedMarkdown passes `fresh`) fades its newest text in.
  const freshTail: FreshTail | undefined =
    streaming && fresh
      ? { steps: fresh, text: freshChars ? children.slice(children.length - freshChars) : "", now }
      : undefined;
  // A block that streamed in while the chat was hidden, or that lands before its first frame back,
  // came while the user was away: it never enters (WebKit would play its suspended entrance on
  // return, shared/pageReveal.ts). It still hands its code over like any live block.
  const away = streaming && !entranceAllowed();
  // A streamed block's entrance (`.cv-enter`) that WebKit never plays is finished, not left at
  // opacity 0 (entranceClock.ts). One timer per page, armed only while a reply streams.
  useLayoutEffect(() => {
    if (streaming) watchStalledEntrances();
  });
  // Footnote definitions draw as the reply's notes, under a rule, in reference order (an
  // unreferenced note last). Cache closed footnotes so streaming tail tokens do O(1) work when
  // there are no footnotes.
  const closedNotes = useMemo(() => {
    let found: { entry: KeyedBlock; index: number }[] | undefined;
    for (let index = 0; index < closedBlocks.length; index += 1) {
      const entry = closedBlocks[index]!;
      if (entry.block.type === "footnote") {
        found ??= [];
        found.push({ entry, index });
      }
    }
    return found ?? EMPTY_NOTES;
  }, [closedBlocks]);
  let tailNotes: { entry: KeyedBlock; index: number }[] | undefined;
  for (let i = 0; i < tailBlocks.length; i += 1) {
    const entry = tailBlocks[i]!;
    if (entry.block.type === "footnote") {
      tailNotes ??= [];
      tailNotes.push({ entry, index: closedBlocks.length + i });
    }
  }
  const notes =
    closedNotes.length === 0 && !tailNotes
      ? EMPTY_NOTES
      : [...closedNotes, ...(tailNotes ?? [])].sort(
          (a, b) => noteRank(a.entry.block, opts) - noteRank(b.entry.block, opts),
        );
  // Notes are displayed in reference order, which may differ from their source order.
  const trailingIndex = notes.at(-1)?.index ?? totalBlocks - 1;
  const draw = (entry: KeyedBlock, index: number, blockTrailing: ReactNode) => {
    if (!artifactRevisions.current.has(entry.block)) {
      artifactRevisions.current.set(entry.block, artifactRevisionRef.current);
    }
    const live = !atMount.current!.has(entry.key);
    if (live && away) awayBlocks.current.add(entry.key);
    // The last block is a fence still arriving. Read from the parsed (safe) tail, not the raw
    // fence count: a closer still being typed is held back (safeTail.ts), so the card stays open
    // until the closed one draws the same lines, and an opener held back after a closed fence does
    // not turn that fence back into an open one.
    const open = streaming && index === totalBlocks - 1 && entry.block.type === "code" && entry.block.open === true;
    if (open) streamedFences.current.add(entry.key);
    return (
      <BlockView
        key={entry.key}
        closed={index < closedCount}
        block={entry.block}
        opts={opts}
        depth={0}
        enter={streaming && live && !awayBlocks.current.has(entry.key)}
        code={open ? "open" : plainCode ? "plain" : live || streamedFences.current.has(entry.key) ? "handoff" : "final"}
        // Only the open block fades its newest text in: a closed block is drawn once and never again.
        tail={index === totalBlocks - 1 && index >= closedCount ? freshTail : undefined}
        trailing={blockTrailing}
        artifactIdentity={artifactIdentity ? `${artifactIdentity}\u0000${entry.key}` : undefined}
        artifactRevision={artifactRevisions.current.get(entry.block)}
      />
    );
  };
  // Memoize closed-block ReactElements so streaming tail tokens reuse exact element & props object
  // references for every closed block while keeping all blocks in one flat sibling array (so a
  // block moving from tail -> closed keeps its key and never unmounts/remounts).
  const trailingInClosed = trailingIndex < closedBlocks.length && notes.length === 0 ? trailing : undefined;
  const closedElements = useMemo<ReactNode[]>(() => {
    if (closedBlocks.length === 0) return EMPTY_NODES;
    const out: ReactNode[] = [];
    for (let index = 0; index < closedBlocks.length; index += 1) {
      const entry = closedBlocks[index]!;
      if (entry.block.type === "footnote") {
        out.push(null);
        continue;
      }
      if (!artifactRevisions.current.has(entry.block)) {
        artifactRevisions.current.set(entry.block, artifactRevisionRef.current);
      }
      const live = !atMount.current!.has(entry.key);
      if (live && away) awayBlocks.current.add(entry.key);
      out.push(
        <BlockView
          key={entry.key}
          closed={index < closedCount}
          block={entry.block}
          opts={opts}
          depth={0}
          enter={streaming && live && !awayBlocks.current.has(entry.key)}
          code={plainCode ? "plain" : live || streamedFences.current.has(entry.key) ? "handoff" : "final"}
          tail={undefined}
          trailing={index === closedBlocks.length - 1 ? trailingInClosed : undefined}
          artifactIdentity={artifactIdentity ? `${artifactIdentity}\u0000${entry.key}` : undefined}
          artifactRevision={artifactRevisions.current.get(entry.block)}
        />,
      );
    }
    return out;
  }, [closedBlocks, closedCount, opts, streaming, plainCode, away, artifactIdentity, trailingInClosed]);
  const childrenNodes: ReactNode[] =
    tailBlocks.length === 0
      ? closedElements
      : closedElements.length === 0
        ? tailBlocks.map((entry, i) =>
            entry.block.type === "footnote" ? null : draw(entry, i, i === trailingIndex ? trailing : undefined),
          )
        : [
            ...closedElements,
            ...tailBlocks.map((entry, i) => {
              const index = closedBlocks.length + i;
              return entry.block.type === "footnote"
                ? null
                : draw(entry, index, index === trailingIndex ? trailing : undefined);
            }),
          ];
  return (
    <ReplyFoldersContext.Provider value={folders}>
      <div className={`cv-md selectable ${className}`}>
        {childrenNodes}
        {notes.length > 0 && (
          <section className="cv-footnotes" role="doc-endnotes">
            <ol>
              {notes.map(({ entry, index }) => draw(entry, index, index === trailingIndex ? trailing : undefined))}
            </ol>
          </section>
        )}
      </div>
    </ReplyFoldersContext.Provider>
  );
}
