// A sent prompt's text in its bubble (UserBubble.tsx). A prompt taller than twenty lines opens on
// them, the last ones fading out under a mask, with Show more under them and Show less once open,
// as Claude's does (Leo 2026-10-21). A block the composer sent as a paste is part of the message's
// one text body under that one fold (promptCollapse.ts `oneBody`, sentPasteJoin), never a card, a
// chevron or a gap inside the bubble (ask-14d16a6247; Leo, 2026-11-07: "Like just don't separate
// these out."). The choice is kept by the row's id (transcriptDisclosure.tsx), so a prompt scrolled
// out and back, or drawn again from history, stays as the reader left it. Find opens a collapsed
// prompt that holds its current match. The bubble keeps the whole text; Copy copies all of it.
import { type ReactNode, useContext, useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT } from "../i18n";
import { FindReveal, foldFind } from "./chatFind";
import {
  COLLAPSED_PROMPT_LINES,
  HUGE_PROMPT_HEAD_CHARS,
  type PasteRange,
  hasHugeTypedPart,
  isHugePrompt,
  looksLongPrompt,
  headParts,
  promptHead,
  recordedBody,
} from "./promptCollapse";
import { useTranscriptDisclosure } from "./transcriptDisclosureModel";
import { type BlockHold, holdBlock } from "./useAnchoredCollapse";
import { Markdown } from "./Markdown";
import { SoftBroken } from "./softBreaks";
import { softBreaks } from "./softBreaksModel";
import { ExpandRow } from "./ExpandRow";
import { isPromptMarkdown } from "./promptMarkdown";
import { UrlChip } from "../chips/LinkChips";
import { githubRefLabel } from "../chips/linkChipsModel";
import { withForeignFiles } from "../chips/linkedText";
import { foreignFileIds, textLinks } from "../chips/paths";
import { deeplinks } from "../composer/deeplinks";
import { CmuxLinkChip } from "../chips/CmuxLinkChip";
import { ToolBadge } from "../chips/ToolBadge";
import { toolOfHref, toolWords } from "../toolMentions";
import { cmuxLinkTarget } from "./cmuxLinks";
import { leadCommand, SkillWordsContext } from "./skillWords";
import { withSkillWords } from "./withSkillWords";
import { Bot } from "./icons";
import { agentText } from "../agentText";
import { experimentArm } from "../../../experiments/experiment";
import { sentPasteJoin } from "./sentPasteJoin.experiment";
import { SentUIPicks } from "./SentUIPick";
import { SentPromptFoldContext } from "./sentPromptFoldContext";
import { sentUIPickSegments } from "./sentUIPickModel";

/// Whether a prompt's text is long, by its row and the bubble's width, for the text it was measured
/// with: a remount (a row scrolled out and back) reads it instead of laying the text out again.
/// Bounded: the oldest prompts go first.
const longPrompts = new Map<string, { text: string; join: unknown; widths: Map<number, boolean> }>();
const LONG_PROMPTS_KEPT = 2000;

type PromptWatchEntry = {
  node: HTMLDivElement;
  read: (width: number) => (() => void) | undefined;
};

type SharedPromptObserver = {
  ctor: typeof ResizeObserver;
  observer: ResizeObserver;
  byTarget: Map<Element, Set<PromptWatchEntry>>;
  pendingHidden: Set<PromptWatchEntry>;
  observingWatch: PromptWatchEntry | null;
  ensureVisibility: (doc: Document) => void;
  releaseVisibilityIfEmpty: () => void;
};

const sharedPromptObservers = new WeakMap<object, SharedPromptObserver>();

function getSharedPromptObserver(key: object, Observer: typeof ResizeObserver): SharedPromptObserver {
  let shared = sharedPromptObservers.get(key);
  if (shared && shared.ctor === Observer) return shared;
  const byTarget = new Map<Element, Set<PromptWatchEntry>>();
  const pendingHidden = new Set<PromptWatchEntry>();
  let stopVisibility: (() => void) | null = null;
  let watchedDoc: Document | null = null;

  const flushWork = (work: Array<{ watch: PromptWatchEntry; width: number }>, inLayoutObserve: boolean) => {
    if (work.length === 0) return;
    // Phase 1: pure batched layout reads (zero interleaved DOM writes or React commits).
    const commits: Array<() => void> = [];
    for (let i = 0; i < work.length; i += 1) {
      const item = work[i]!;
      const commit = item.watch.read(item.width);
      if (commit) commits.push(commit);
    }
    // Phase 2: at most one synchronous React commit if any prompt disagreed with its initial guess.
    // The fold it decides commits inside the delivery (flushSync) only when it disagrees with the
    // rendered guess, so the frame being drawn paints it with zero layout shift (Leo, 2026-11-15).
    // A synchronous mock delivery during `observe()` is already inside `useLayoutEffect`, where
    // React flushes state updates before paint without `flushSync` (calling `flushSync` there warns).
    if (commits.length > 0) {
      if (inLayoutObserve) {
        for (let i = 0; i < commits.length; i += 1) commits[i]!();
      } else {
        flushSync(() => {
          for (let i = 0; i < commits.length; i += 1) commits[i]!();
        });
      }
    }
  };

  const ensureVisibility = (doc: Document) => {
    if (stopVisibility && watchedDoc === doc) return;
    stopVisibility?.();
    watchedDoc = doc;
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || pendingHidden.size === 0) return;
      const work: Array<{ watch: PromptWatchEntry; width: number }> = [];
      for (const watch of pendingHidden) {
        if (!watch.node.isConnected) continue;
        const box = watch.node.parentElement ?? watch.node;
        work.push({ watch, width: Math.round(box.clientWidth) });
      }
      pendingHidden.clear();
      flushWork(work, false);
    }, doc);
  };

  const releaseVisibilityIfEmpty = () => {
    if (byTarget.size === 0 && stopVisibility) {
      stopVisibility();
      stopVisibility = null;
      watchedDoc = null;
      pendingHidden.clear();
    }
  };

  const state: SharedPromptObserver = {
    ctor: Observer,
    observer: null as unknown as ResizeObserver,
    byTarget,
    pendingHidden,
    observingWatch: null,
    ensureVisibility,
    releaseVisibilityIfEmpty,
  };
  state.observer = new Observer((entries?: ResizeObserverEntry[]) => {
    const work: Array<{ watch: PromptWatchEntry; width: number }> = [];
    if (!entries || entries.length === 0) {
      if (state.observingWatch) {
        if (state.observingWatch.node.isConnected) work.push({ watch: state.observingWatch, width: 0 });
      } else {
        for (const set of byTarget.values()) {
          for (const watch of set) {
            if (watch.node.isConnected) work.push({ watch, width: 0 });
          }
        }
      }
    } else {
      const latestByTarget = new Map<Element, ResizeObserverEntry>();
      let untargetedWidth: number | undefined;
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        if (entry.target) latestByTarget.set(entry.target, entry);
        else untargetedWidth = Math.round(entry.borderBoxSize?.[0]?.inlineSize ?? entry.contentRect?.width ?? 0);
      }
      for (const [target, entry] of latestByTarget) {
        const set = byTarget.get(target);
        if (!set) continue;
        const width = Math.round(entry.borderBoxSize?.[0]?.inlineSize ?? entry.contentRect?.width ?? 0);
        for (const watch of set) {
          if (watch.node.isConnected) work.push({ watch, width });
        }
      }
      if (untargetedWidth !== undefined) {
        if (state.observingWatch) {
          if (state.observingWatch.node.isConnected) work.push({ watch: state.observingWatch, width: untargetedWidth });
        } else {
          for (const set of byTarget.values()) {
            for (const watch of set) {
              if (watch.node.isConnected) work.push({ watch, width: untargetedWidth });
            }
          }
        }
      }
    }
    if (work.length === 0) return;
    const doc = watchedDoc ?? work[0]?.watch.node.ownerDocument;
    if (doc && isPageHidden(doc)) {
      for (let i = 0; i < work.length; i += 1) pendingHidden.add(work[i]!.watch);
      return;
    }
    flushWork(work, state.observingWatch !== null);
  });
  sharedPromptObservers.set(key, state);
  return state;
}

function watchPromptBubble(
  key: object,
  Observer: typeof ResizeObserver,
  target: Element,
  watch: PromptWatchEntry,
): () => void {
  const shared = getSharedPromptObserver(key, Observer);
  shared.ensureVisibility(watch.node.ownerDocument);
  let set = shared.byTarget.get(target);
  const alreadyObserved = set !== undefined && set.size > 0;
  if (!set) {
    set = new Set();
    shared.byTarget.set(target, set);
  }
  set.add(watch);
  if (alreadyObserved && typeof shared.observer.unobserve === "function") {
    shared.observer.unobserve(target);
  }
  shared.observingWatch = watch;
  try {
    shared.observer.observe(target);
  } finally {
    shared.observingWatch = null;
  }
  return () => {
    shared.pendingHidden.delete(watch);
    const current = shared.byTarget.get(target);
    if (!current) {
      shared.releaseVisibilityIfEmpty();
      return;
    }
    current.delete(watch);
    if (current.size === 0) {
      shared.byTarget.delete(target);
      if (typeof shared.observer.unobserve === "function") {
        shared.observer.unobserve(target);
      } else if (shared.byTarget.size === 0) {
        shared.observer.disconnect();
      }
    }
    shared.releaseVisibilityIfEmpty();
  };
}

export function PromptText({
  rowId,
  messageAt,
  text,
  pasted,
  show,
  children,
  huge: hugeTyped,
  findText,
}: {
  rowId: string;
  messageAt?: number;
  /// The prompt as recorded: what Find searches and the paste ranges point into.
  text: string;
  /// What Find searches when it is more than `text` (an inline prompt's text files' bodies), so a
  /// match there opens the fold.
  findText?: string;
  pasted?: readonly PasteRange[];
  /// How a typed part reads in the bubble (a `data:` image as its name, UserBubble.tsx).
  show: (text: string) => string;
  /// Ordered attachments share this fold; opening a pasted block also opens the prompt.
  /// `head`: the prompt is huge and collapsed, so only its first `HUGE_PROMPT_HEAD_CHARS` of text
  /// need drawing (`headParts`).
  /// `collapsed`: the prompt draws folded, so a paste apart from its body needs only its head.
  children?: (open: () => void, head: boolean, collapsed: boolean) => ReactNode;
  /// Whether its text is huge (`hasHugeTypedPart` of its joined body), for `children`.
  huge?: boolean;
}) {
  const t = useT();
  const id = useId();
  const join = experimentArm(sentPasteJoin);
  const parts = useMemo(() => recordedBody(text, pasted ?? [], join), [text, pasted, join]);
  const [open, setOpen] = useTranscriptDisclosure(`prompt:${rowId}`);
  // Whether the prompt is taller than the collapsed lines: guessed from its text until laid out,
  // then measured against its line height (open or closed), again when its width changes. A
  // measure is of one text: a bubble drawn again with another prompt guesses again.
  // A huge part is long too, so it never draws whole before it is measured.
  const guess = looksLongPrompt(text) || parts.length > 3 || hasHugeTypedPart(parts);
  const [measured, setMeasured] = useState<{ parts: typeof parts; long: boolean }>();
  // A huge prompt is always long: collapsed it draws only its head, and a measure of that head
  // (which `show` may shrink to a label) must never unclamp it, or it would flip between head and
  // whole text without end. Its Show more stays; the cost is at most a needless one.
  // Its body, pastes and all; an inline prompt says (`huge`).
  const huge = hugeTyped ?? hasHugeTypedPart(parts);
  const long = huge || (measured?.parts === parts ? measured.long : guess);
  const collapsed = long && !open;
  // What a pick's chip in the body opens with it (SentUIPick.tsx SentUIPickChip).
  const fold = useMemo(() => ({ rowId, collapsed, open: () => setOpen(true) }), [rowId, collapsed, setOpen]);
  // A huge prompt draws literally, and collapsed only its head: the clamp hides the rest anyway,
  // and laying out megabytes of hidden text froze the chat (promptCollapse.ts HUGE_PROMPT_CHARS).
  const head = huge && collapsed;
  const body = useRef<HTMLDivElement>(null);
  /// Whether this mount has measured once: only its first measure may read a kept answer.
  const measuredHere = useRef(false);
  useLayoutEffect(() => {
    const node = body.current;
    if (!node) return;
    // Reuse the kept fold measure for this text/width on first mount (LRU-promoted on hit).
    const kept = (width: number) => {
      const entry = width > 0 ? longPrompts.get(rowId) : undefined;
      if (!entry) return undefined;
      longPrompts.delete(rowId);
      longPrompts.set(rowId, entry);
      return entry.text === text && entry.join === join ? entry.widths.get(width) : undefined;
    };
    let renderedLong = long;
    const read = (width: number): (() => void) | undefined => {
      const first = !measuredHere.current;
      measuredHere.current = true;
      const plan = (next: boolean): (() => void) | undefined => {
        if (next === renderedLong) return undefined;
        renderedLong = next;
        return () =>
          setMeasured((last) => ((last?.parts === parts ? last.long : guess) === next ? last : { parts, long: next }));
      };
      const known = first ? kept(width) : undefined;
      if (known !== undefined) return plan(known);
      if (!first) longPrompts.delete(rowId);
      // The node's own window: a test DOM may install none as a global.
      const style = node.ownerDocument.defaultView?.getComputedStyle?.(node);
      const lineHeight = parseFloat(style?.lineHeight ?? "");
      // One measure open or clamped: the boxes its content is laid out in (`laidOutHeight`). Drawn
      // whole the text is no box of its own (CSS `display: contents`, so the bubble insets its text
      // as before), clamped it is a clipping box, and neither changes its content's boxes. Two
      // measures (its lines' Range open, its scrollHeight clamped) disagreed on text clipped inside
      // it, a folded pick's report: Show less flipped the fold until React's update limit.
      const height = laidOutHeight(node);
      // No layout (a test DOM) keeps the guess.
      if (!height || !Number.isFinite(lineHeight)) return undefined;
      const next = height > COLLAPSED_PROMPT_LINES * lineHeight + 1;
      // Folded, a huge typed part or a long paste draws only its head, and a head can read short
      // (a run of zero-width characters, a label) where the whole is long. So a measure of a head
      // only confirms the fold, never lifts it: lifting it would draw the whole, measure long, fold
      // to the head again, and loop until React's update limit. Only the whole text, drawn open or
      // unfolded, can measure short. One rule for typed and pasted parts.
      if (!next && (head || node.querySelector("[data-prompt-head]"))) return undefined;
      if (first && width > 0) {
        let entry = longPrompts.get(rowId);
        if (!entry || entry.text !== text || entry.join !== join) entry = { text, join, widths: new Map() };
        longPrompts.delete(rowId);
        longPrompts.set(rowId, entry);
        entry.widths.set(width, next);
        if (longPrompts.size > LONG_PROMPTS_KEPT) longPrompts.delete(longPrompts.keys().next().value!);
      }
      // Confirming the guess changes no UI: skip `flushSync` completely so scrolling over user
      // prompts never forces synchronous React work. A disagreement still updates before paint.
      return plan(next);
    };
    // Measured from the shared per-window observer's delivery, after the frame's layout and before
    // its paint, never in this commit: a layout read here forced a layout of the transcript in the
    // middle of the commit that mounts rows, once per prompt a scroll brings in (Leo, 2026-11-11:
    // "scrolling up is slow and it layout shift and everythng lag"). A test DOM with no observer
    // measures here.
    const view = node.ownerDocument.defaultView;
    const Observer = view?.ResizeObserver ?? (typeof ResizeObserver === "function" ? ResizeObserver : undefined);
    if (typeof Observer !== "function") {
      read(0)?.();
      return;
    }
    // The bubble: a text drawn whole has no box to observe.
    return watchPromptBubble(view ?? node.ownerDocument, Observer, node.parentElement ?? node, { node, read });
  }, [parts, guess, long, open, children, head, rowId, text, join]);
  const shownParts = useMemo(
    () =>
      head ? headParts(parts, HUGE_PROMPT_HEAD_CHARS, (part) => (part.kind === "text" ? part.text : undefined)) : parts,
    [head, parts],
  );
  // Show more and Show less hold what the reader looks at ("just expand the area at the bottom and
  // you're in the same place"); the bubble takes its new height in one frame (no height is animated,
  // cmuxterm-hq docs/design/transcript-motion-model.md rule 7) and the transcript places the rows
  // under it once:
  // - Show more holds the bubble's top: the text grows below it.
  // - Show less with the view where Show more left it holds the same top, so the pair puts the view
  //   back where it was however often the reader does it (`holdBlock`; Leo, 2026-11-08: "as you do
  //   that more and more ... there's the drift").
  // - Show less after a scroll (under a long prompt scrolled down to) holds the bubble's top while it
  //   is in view, else the button, where the reader clicked it.
  // At the very bottom a close pins the bottom, as every close there does (VirtualTranscript).
  const more = () => body.current?.parentElement?.querySelector<HTMLElement>(":scope > .cv-user__more") ?? null;
  const held = useRef<BlockHold["current"]>(undefined);
  const showMore = (next: boolean) => {
    const bubble = body.current?.parentElement;
    if (bubble) holdBlock(bubble, more(), held, next);
    setOpen(next);
  };
  // Find's current match in this prompt opens it; one in a typed part past the fold, or in a paste,
  // needs it open to draw.
  const reveal = useContext(FindReveal);
  const needle = reveal && reveal.rowId === rowId ? reveal.needle : "";
  const hit = Boolean(needle && foldFind(findText ?? text).includes(needle));
  const revealStateRef = useRef({ collapsed, setOpen });
  useLayoutEffect(() => {
    revealStateRef.current = { collapsed, setOpen };
  });
  useLayoutEffect(() => {
    // A prompt found long only once laid out (a paste, a narrow wrap) opens then; Show less after
    // that stays shut.
    const state = revealStateRef.current;
    if (!hit || !long || !state.collapsed) return;
    state.setOpen(true);
    reveal?.repaint();
  }, [hit, reveal, long]);
  return (
    <>
      <div ref={body} id={id} className={`cv-user__text${collapsed ? " is-clamped is-faded" : ""}`}>
        <SentPromptFoldContext.Provider value={fold}>
          {children
            ? children(() => setOpen(true), head, collapsed)
            : shownParts.map((part, index) =>
                part.kind === "text" ? (
                  <PromptTyped
                    key={index}
                    messageAt={messageAt}
                    text={part.text}
                    show={show}
                    plain={"huge" in part && part.huge === true}
                    slot={`typed:${index}`}
                    lead={index === 0}
                  />
                ) : (
                  <PastedText key={index} text={part.text} collapsed={collapsed} />
                ),
              )}
        </SentPromptFoldContext.Provider>
      </div>
      {long && (
        <ExpandRow
          className="cv-user__more"
          open={!collapsed}
          controls={id}
          onToggle={() => showMore(collapsed)}
          label={t(collapsed ? "message.more" : "message.less")}
        />
      )}
    </>
  );
}

/// How tall `node`'s content is laid out, whether `node` is a box (clamped) or none (`display:
/// contents`, drawn whole): from the top of its first box to the bottom of its last, each child an
/// element's border box or a text's lines, going through children that are no box themselves. What
/// a box clips inside it (a folded chip's report, a scroller's hidden lines) counts as the box, as
/// it is drawn, never as the text it holds; a Range over all the text would count that text.
/// 0 with no layout (a test DOM).
function laidOutHeight(node: Node): number {
  const view = node.ownerDocument?.defaultView;
  const range = node.ownerDocument?.createRange();
  if (!view || !range || typeof range.getBoundingClientRect !== "function") return 0;
  let top = Infinity;
  let bottom = -Infinity;
  const add = (rect: { top: number; bottom: number; width: number; height: number }) => {
    // An undrawn box (display: none) or blank text between blocks has no extent.
    if (!rect.width && !rect.height) return;
    top = Math.min(top, rect.top);
    bottom = Math.max(bottom, rect.bottom);
  };
  const visit = (parent: Node) => {
    for (let child = parent.firstChild; child; child = child.nextSibling) {
      if (child.nodeType === 3) {
        range.selectNodeContents(child);
        add(range.getBoundingClientRect());
      } else if (child.nodeType === 1) {
        const element = child as Element;
        if (view.getComputedStyle?.(element)?.display === "contents") visit(element);
        else add(element.getBoundingClientRect());
      }
    }
  };
  visit(node);
  return bottom > top ? bottom - top : 0;
}

/// One typed block of a sent prompt: Markdown when it is written in Markdown (promptMarkdown.ts),
/// else its literal text, its line breaks kept (the bubble's `pre-wrap`), a bare web address as a
/// link, and break points in long tokens. A sent prompt's inline parts draw theirs with it too
/// (InlinePromptContent.tsx), so a placed prompt reads as a legacy one does.
export function PromptTyped({
  text,
  messageAt,
  show,
  plain,
  slot = "typed:0",
  lead = false,
}: {
  text: string;
  messageAt?: number;
  /// It starts the prompt: its first word draws as a command when it names any (skillWords.ts
  /// leadCommand), as the composer draws the prompt's first word.
  lead?: boolean;
  show: (text: string) => string;
  /// Which typed part of the prompt it is, keying its picks' disclosures (SentUIPick.tsx).
  slot?: string;
  /// Draw it as one literal text node (a huge prompt's part; promptCollapse.ts HUGE_PROMPT_CHARS).
  plain?: boolean;
}) {
  const shown = show(text);
  // A skill's `/name` draws as the composer's command words do, its description on hover.
  // The prompt's first word lights for any command, as in the composer (a sent `/compact`).
  const { words: skills, leading: allCommands } = useContext(SkillWordsContext);
  const leading = lead ? allCommands : undefined;
  // The Markdown renderer reads skills by name in its own text runs: the command the prompt starts
  // with joins them for this prompt (a later mid-prompt `/name` of it lights too, the cost of a
  // renderer that does not know where the prompt starts).
  const first = useMemo(
    () =>
      lead && !plain && !isHugePrompt(text) && isPromptMarkdown(text) ? leadCommand(shown, allCommands) : undefined,
    [lead, plain, text, shown, allCommands],
  );
  const markdownSkills = useMemo(
    () => (first && !skills.has(first.word) ? new Map(skills).set(first.word, first.description) : skills),
    [first, skills],
  );
  // An inspector pick the composer sent draws as its chip, opening its report in place (SentUIPick.tsx),
  // in a huge prompt too: the chip draws a line, never the report, and the text around it stays
  // literal (`plain` passed on, and a huge part is still huge).
  const picks = sentUIPickSegments(text);
  if (picks)
    return (
      <SentUIPicks
        segments={picks}
        slot={slot}
        // The prompt's first words are in its first text segment with any: a pick before it is an
        // attachment placed in the text, which the composer's first word skips too.
        typed={(part, index) => (
          <PromptTyped
            text={part}
            messageAt={messageAt}
            show={show}
            plain={plain}
            lead={lead && index === picks.findIndex((segment) => segment.kind === "text" && segment.text.trim())}
          />
        )}
      />
    );
  if (plain || isHugePrompt(text)) return <span className="cv-user__typed">{plainWithForeignFiles(shown)}</span>;
  // Drawn as Markdown, the renderer reads its code as send does (`commonmark`) and lights skills
  // only in its own plain text.
  return isPromptMarkdown(text) ? (
    <Markdown
      className="cv-user__markdown"
      thumbnails={false}
      skills={markdownSkills}
      tools
      commonmark
      messageAt={messageAt}
    >
      {shown}
    </Markdown>
  ) : (
    <span className="cv-user__typed">
      {(skills.size || leading?.size) && shown.includes("/") ? (
        withSkillWords(shown, skills, (piece, key) => <LiteralText key={key} text={piece} />, leading)
      ) : (
        <LiteralText text={shown} />
      )}
    </span>
  );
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
function LiteralText({ text }: { text: string }) {
  // `@computer-use` and `@browser-use` draw as their badges, as the composer drew them (chips/ToolBadge.tsx).
  const tools = toolWords(text);
  if (tools.length) {
    const out: ReactNode[] = [];
    let at = 0;
    tools.forEach((word, index) => {
      if (word.start > at) out.push(<LiteralText key={`w${index}`} text={text.slice(at, word.start)} />);
      out.push(<ToolBadge key={`b${index}`} tool={toolOfHref(word.href)!.id} />);
      at = word.end;
    });
    if (at < text.length) out.push(<LiteralText key="wt" text={text.slice(at)} />);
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
  const rawWeb = textLinks(text);
  const web: { start: number; end: number; value: string; app: boolean }[] = [];
  for (let i = 0; i < rawWeb.length; i += 1) {
    const link = rawWeb[i]!;
    if (link.kind === "url") web.push({ start: link.start, end: link.end, value: link.value, app: false });
  }
  const rawApp = deeplinks(text);
  let app: { start: number; end: number; value: string; app: boolean }[] | undefined;
  for (let i = 0; i < rawApp.length; i += 1) {
    const link = rawApp[i]!;
    if (!link.href.startsWith("https:")) {
      (app ??= []).push({ start: link.start, end: link.end, value: link.href, app: true });
    }
  }
  if (!app) return web;
  const out: { start: number; end: number; value: string; app: boolean }[] = [];
  for (let i = 0; i < web.length; i += 1) {
    const link = web[i]!;
    let overlaps = false;
    for (let j = 0; j < app.length; j += 1) {
      const other = app[j]!;
      if (link.start < other.end && other.start < link.end) {
        overlaps = true;
        break;
      }
    }
    if (!overlaps) out.push(link);
  }
  for (let j = 0; j < app.length; j += 1) out.push(app[j]!);
  return out.sort((a, b) => a.start - b.start);
}

/// A paste another agent wrote, apart from the message's body (promptCollapse.ts `agentPaste`): its characters on
/// their own lines, literal, under the prompt's one fold, with a quiet "Pasted from <agent>" line over
/// it so it never passes as the person's words (ask-fa4c523fa8). No card, no label to open and no
/// fold of its own (ask-14d16a6247). A text file's body, its chip opened (InlinePromptContent.tsx
/// PromptTextFile), draws the same, with no line over it (`file`).
/// Folded, a long one draws only its head, far more than the fold shows (HUGE_PROMPT_HEAD_CHARS), so
/// a megabyte lays out no more than a short one. model.ts estimates the same.
export function PastedText({ text, collapsed, file }: { text: string; collapsed: boolean; file?: boolean }) {
  const t = useT();
  const from = useMemo(() => {
    if (file) return undefined;
    const found = agentText(text);
    if (!found.signals.length) return undefined;
    return found.from ? t("transcript.pastedFrom", { name: found.from }) : t("transcript.pastedFromAgent");
  }, [text, t, file]);
  const shown = collapsed ? promptHead(text, HUGE_PROMPT_HEAD_CHARS) : text;
  return (
    // A cut head: the fold's measure of it may only confirm the fold (PromptText).
    <span className="cv-user__pasted" dir="auto" data-prompt-head={shown === text ? undefined : ""}>
      {from && (
        <span className="cv-user__pasted-from" data-find-skip="">
          <Bot size={12} />
          {from}
        </span>
      )}
      {shown}
    </span>
  );
}
