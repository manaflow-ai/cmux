// An opened shell call: a "Shell" card with the folder it ran in (a leading `cd ~/wt/lanes/x &&`
// reads as "x" beside the label), Wrap lines and Copy, the command in a block of its own with its
// words in their code colors ("$ grep -nE …", shellHighlight.ts), its output (the end of a long one)
// under it and, when the command failed, its exit code between the two; a caller's `footer` closes the card. Past
// eight lines the output scrolls inside an eight-line box, its bottom edge fading while more lies
// under it and no Show all row (BlockParts.tsx), so a long or streaming output
// never pushes the transcript down; while the command runs the box follows its newest line unless
// the reader scrolled up. By default the output wraps its long lines down under their start, but a
// table keeps each printed row on its own line, columns aligned, its right edge fading while more
// lies past (blockWrap.ts `outputWraps`); Wrap lines flips every output block the other way.
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { cornerAction } from "./cornerActions";
import { memo, useLayoutEffect, useMemo, useRef, useState, type ReactNode, type RefObject } from "react";
import { flushSync } from "react-dom";
import { useT } from "../i18n";
import { outputWraps, useBlockWrap } from "./blockWrap";
import { Lines, WrapButton } from "./BlockParts";
import {
  createHiddenLineCounter,
  lineCount,
  PREVIEW_LINES,
  SIDEWAYS_SCROLLER,
  usePreview,
  useSidewaysEdge,
} from "./blockPartsModel";
import { useLineWindow } from "./lineWindow";
import { commandFolder } from "./commandFolder";
import { CopyButton } from "./CopyButton";
import { menuPartRef } from "./menuParts";
import { moreBelow, useMoreBelowOn } from "./moreBelow";
import { SHELL_ROLE_COLOR, shellTokens } from "./shellHighlight";
import { OutputMore } from "./toolOutput";
import { useOutput } from "./toolOutputModel";

export function ShellBlock({
  id,
  command,
  output,
  exitCode,
  reveal,
  whole = false,
  cut,
  footer,
  live = false,
  took,
  pending = false,
  reserve = false,
  holdExit = false,
}: {
  id?: string;
  /** Bumped when Find in Chat reveals the call: shows the whole output, not only its end. */
  reveal?: number;
  command?: string;
  output?: string;
  exitCode?: number;
  /** Never cut to a preview (a command a permission ask is about). */
  whole?: boolean;
  /** The output starts after the beginning of what the command printed (a read tail). */
  cut?: boolean;
  /** The card's last line, under the exit code (a background task's Open in terminal). */
  footer?: ReactNode;
  /** The command still runs: its output may yet run past the right edge (conversation.css `data-live`). */
  live?: boolean;
  /** How long the finished command took ("4.2s", "1h 4m 3s"), beside the label; its row draws no time. */
  took?: string;
  /** Its output is being read (a background task's, backgroundTaskOutput.ts): a quiet placeholder in
   *  the output box until it comes. */
  pending?: boolean;
  /** The output box keeps the height a cut output fills (eight lines), whatever comes, so output
   *  landing in a card drawn before it never moves the rows under it. */
  reserve?: boolean;
  /** The exit code's line stands, empty, until a code comes: a failed task's code read later lands
   *  in it instead of pushing the output down. */
  holdExit?: boolean;
}) {
  const t = useT();
  const raw = useOutput(output, reveal);
  const { folder, rest } = command ? commandFolder(command) : { folder: undefined, rest: undefined };
  const shaped = useMemo(() => outputWraps(raw.text), [raw.text]);
  const [wrap] = useBlockWrap("output", shaped);
  const body = useRef<HTMLPreElement>(null);
  const outputRef = useRef<HTMLSpanElement>(null);
  const countHidden = useMemo(() => createHiddenLineCounter(), []);
  // Keep the absolute line offset for chunk identity as the live tail slides. The shown
  // suffix and the full output have the same final newline, if any.
  const shownStartLine = countHidden(raw.cut && raw.text && raw.shown ? raw.text.slice(0, -raw.shown.length) : "");
  const shownLines = lineCount(raw.shown);
  const lines = whole ? 0 : shownStartLine + shownLines;
  // Wrapped, a few printed lines can still take more than eight rows (one 10,000-character line):
  // they scroll in an eight-row box too, as a call's output does (outputViewport.ts).
  const tall = useWrappedRows(body, outputRef, wrap && lines > 0 && lines <= PREVIEW_LINES);
  const preview = usePreview(lines, reveal, tall);
  const marked = raw.cut || Boolean(cut && raw.shown);
  // The line window includes the final empty split element, the accessible count does not.
  const slots = shownLines + (raw.shown?.endsWith("\n") ? 1 : 0);
  const lineWindow = useLineWindow(body, slots, preview.cut && !live, t("shell.label"), shownLines);
  useSidewaysEdge(body);
  // Following first, so the fade reads where the box ends up, not where it was.
  useFollowEnd(body, outputRef, raw.shown, live && preview.cut);
  useMoreBelowOn(body, raw.shown);
  return (
    <div className="cv-shell" id={id} ref={menuPartRef({ command, output: raw.text })}>
      <div className="cv-shell__label">
        <span className="cv-shell__title">
          {t("shell.label")}
          {folder && (
            <span
              className="cv-shell__folder"
              data-find-skip
              /* tooltip-allow: the full `cd …` prefix shows nowhere else (the command line drops it) */
              title={command!.slice(0, command!.length - rest!.length).trim()}
            >
              {folder}
            </span>
          )}
          {took && (
            <span className="cv-shell__time" data-find-skip>
              {took}
            </span>
          )}
        </span>
        <span className="cv-shell__actions">
          {/* One choice for every Shell block (blockWrap.ts): shown on this block's hover or focus only,
              so Verbose's open blocks don't repeat it; the chat menu's Transcript view has it at rest. */}
          <WrapButton kind="output" shaped={shaped} className={`${cornerAction()} cv-shell__wrap`} />
          {raw.text && <CopyButton text={raw.text} label={t("turn.copy")} />}
        </span>
      </div>
      {rest && <ShellCommand command={rest} />}
      {exitCode !== undefined && exitCode !== 0 ? (
        // Between the command and its output, in the error tone, as Claude Code desktop opens a
        // failed call ("$ ls fixtures", "Exit code 1", then what it printed). The block's own words,
        // not the output: Find in Chat does not count them (chatFind.ts).
        <div className="cv-shell__exit" data-find-skip>
          {t("shell.exit", { code: exitCode })}
        </div>
      ) : (
        holdExit && <div className="cv-shell__exit" data-held="" aria-hidden="true" />
      )}
      {/* Empty (a command with no output yet), it draws nothing (conversation.css). */}
      <pre
        ref={body}
        className="cv-shell__body selectable"
        data-wrap={wrap}
        data-preview={preview.attribute}
        data-live={live || undefined}
        data-reserve={reserve || undefined}
        aria-busy={pending || undefined}
        {...SIDEWAYS_SCROLLER}
      >
        {marked && (
          <span className="cv-output-cut" aria-hidden="true">
            …
          </span>
        )}
        {raw.shown ? (
          <span ref={outputRef} className="cv-shell__output">
            <Lines
              text={raw.shown}
              windowed={live && !raw.all}
              startLine={shownStartLine}
              lineWindow={preview.cut && !live ? lineWindow : undefined}
            />
          </span>
        ) : pending ? (
          // Three faint bars where the output will print; no words to read or find.
          <span className="cv-shell__pending" aria-hidden="true" data-find-skip="">
            <span />
            <span />
            <span />
          </span>
        ) : null}
      </pre>
      <OutputMore output={raw} />
      {footer}
    </div>
  );
}

/**
 * The command line, its words colored by role. Memoized on the command string: the output streaming
 * under it re-renders the card, never this, so a command is tokenized once however many chunks
 * arrive (ShellBlock.test.tsx). Its words are one Find run (`data-find-join`), so a match may span
 * the colored parts as it spans the words; the `$ ` prompt is not the command's text, so Find and a
 * selection's copy skip it.
 */
export const ShellCommand = memo(function ShellCommand({ command }: { command: string }) {
  const lines: ReactNode[][] = [[]];
  for (const [index, token] of shellTokens(command).entries()) {
    const parts = token.text.split("\n");
    for (const [at, part] of parts.entries()) {
      if (at > 0) lines.push([]);
      const text = at < parts.length - 1 ? `${part}\n` : part;
      if (!text) continue;
      const line = lines[lines.length - 1]!;
      line.push(
        token.role ? (
          // oxlint-disable-next-line react/no-array-index-key -- a token's place is its identity.
          <span key={`${index}.${at}`} data-role={token.role} style={{ color: SHELL_ROLE_COLOR[token.role] }}>
            {text}
          </span>
        ) : (
          text
        ),
      );
    }
  }
  return (
    <pre className="cv-shell__command selectable" data-find-join="">
      {lines.map((line, index) => (
        // oxlint-disable-next-line react/no-array-index-key -- a line's place is its identity.
        <span key={index} className="cv-line">
          {index === 0 && (
            <span className="cv-shell__prompt" data-find-skip="" aria-hidden="true">
              ${" "}
            </span>
          )}
          {line}
        </span>
      ))}
    </pre>
  );
});

/// Whether the output in `ref` takes more than `PREVIEW_LINES` rows, while `watching` (wrapped, with
/// no more printed lines than the cap: more lines are cut by their count). It measures the output
/// span, whose height the box's own cap never changes, once on mount and on each resize, so a reflow
/// (the font loading, the pane narrowing) or a streamed chunk updates it.
function useWrappedRows(
  ref: RefObject<HTMLElement | null>,
  outputRef: RefObject<HTMLSpanElement | null>,
  watching: boolean,
): boolean {
  const [tall, setTall] = useState(false);
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box || !watching) return;
    const view = box.ownerDocument.defaultView;
    let cachedOutput: Element | null = null;
    let cachedRow = 0;
    const resolveOutput = (): Element | null => {
      if (cachedOutput && cachedOutput.isConnected && box.contains(cachedOutput)) return cachedOutput;
      const refNode = outputRef.current;
      cachedOutput =
        refNode && refNode.isConnected && box.contains(refNode) ? refNode : box.querySelector(".cv-shell__output");
      return cachedOutput;
    };
    const readLineHeight = (): number => {
      const parsed = parseFloat(view?.getComputedStyle(box).lineHeight ?? "");
      cachedRow = Number.isFinite(parsed) && parsed > 0 ? parsed : 0;
      return cachedRow;
    };
    let lastTall: boolean | undefined;
    const readTall = (refreshLineHeight: boolean): boolean | undefined => {
      const output = resolveOutput();
      if (!output) return false;
      const outputHeight = output.getBoundingClientRect().height;
      // Ignore hidden-tab 0x0 collapse so wrapped shell blocks keep their preview state across tab switches.
      if (outputHeight <= 0 && box.clientWidth <= 0 && box.clientHeight <= 0 && lastTall !== undefined) {
        return undefined;
      }
      const row = refreshLineHeight || !(cachedRow > 0) ? readLineHeight() : cachedRow;
      return row > 0 && outputHeight > PREVIEW_LINES * row + 1;
    };
    const applyTall = (next: boolean | undefined, sync: boolean) => {
      if (next === undefined || next === lastTall) return;
      lastTall = next;
      const commit = () => setTall(next);
      if (sync) {
        // row-motion-ok: pre-paint ResizeObserver wrapped-output overflow check in Phase 2 (no row self-motion)
        flushSync(commit);
      } else {
        commit();
      }
    };
    const measure = (refreshLineHeight: boolean) => applyTall(readTall(refreshLineHeight), false);
    measure(true);
    if (!view?.ResizeObserver) return;
    // Everything that can throw runs before the observers exist, so the cleanup below always owns them.
    const doc = box.ownerDocument;
    let pending = false;
    let pendingRefreshLineHeight = false;
    let observing = false;
    const measureOrDefer = (refreshLineHeight: boolean, fromObserver: boolean): (() => void) | void => {
      if (isPageHidden(doc)) {
        pending = true;
        if (refreshLineHeight) pendingRefreshLineHeight = true;
        return;
      }
      const next = readTall(refreshLineHeight);
      if (next === undefined || next === lastTall) return;
      if (fromObserver) {
        const useSync = observing;
        return () => applyTall(next, useSync);
      }
      applyTall(next, false);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        const refresh = pendingRefreshLineHeight;
        pending = false;
        pendingRefreshLineHeight = false;
        measure(refresh);
      }
    }, doc);
    const stops = new Map<Element, () => void>();
    const onBoxResize = () => measureOrDefer(true, true);
    const onOutputResize = () => measureOrDefer(false, true);
    const onUiScaleChange = () => {
      measureOrDefer(true, false);
    };
    const watchNode = (node: Element | null, onResize: () => (() => void) | void) => {
      if (!node || stops.has(node)) return;
      stops.set(node, observeElementResize(node, onResize));
    };
    watchNode(box, onBoxResize);
    watchNode(resolveOutput(), onOutputResize);
    observing = true;
    const changed = new view.MutationObserver(() => {
      cachedOutput = null;
      const output = resolveOutput();
      for (const [el, stop] of stops) {
        if (el !== box && el !== output) {
          stop();
          stops.delete(el);
        }
      }
      watchNode(output, onOutputResize);
      measureOrDefer(true, false);
    });
    changed.observe(box, { childList: true });
    view.addEventListener?.("cmux-ui-scale-change", onUiScaleChange);
    return () => {
      stopVisibility();
      view.removeEventListener?.("cmux-ui-scale-change", onUiScaleChange);
      for (const stop of stops.values()) stop();
      stops.clear();
      changed.disconnect();
    };
  }, [ref, outputRef, watching]);
  return watching && tall;
}

/// While `following`, keeps the box scrolled to its newest line as `content` grows, unless the
/// reader scrolled up from the end; scrolling back to the end follows again. A late reflow (the mono
/// font loading, the pane resizing) grows the content without a scroll, so a resize of the box or
/// of its output pins the end again too. The output span may be a new node after any change (it
/// goes when the output empties), so each change re-aims the observer at the current one. One
/// scroll listener and one ResizeObserver for as long as it follows, and per change of `content`
/// one ref check of the output and one assignment.
function useFollowEnd(
  ref: RefObject<HTMLElement | null>,
  outputRef: RefObject<HTMLSpanElement | null>,
  content: unknown,
  following: boolean,
) {
  const away = useRef(false);
  const pendingFollow = useRef(false);
  const watch = useRef<{
    onResize: () => (() => void) | undefined;
    stopBox: () => void;
    output: Element | null;
    stopOutput: (() => void) | null;
  } | null>(null);
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box) return;
    const doc = box.ownerDocument;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pendingFollow.current) {
        pendingFollow.current = false;
        if (!away.current && box.isConnected) box.scrollTop = box.scrollHeight;
      }
    }, doc);
    return () => {
      stopVisibility();
      pendingFollow.current = false;
    };
  }, [ref]);
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box || !following) return;
    const doc = box.ownerDocument;
    const onScroll = () => {
      away.current = moreBelow(box);
      if (away.current) pendingFollow.current = false;
    };
    box.addEventListener("scroll", onScroll, { passive: true });
    const view = doc.defaultView;
    if (view?.ResizeObserver) {
      const onResize = () => {
        if (away.current) return undefined;
        if (isPageHidden(doc)) {
          pendingFollow.current = true;
          return undefined;
        }
        pendingFollow.current = false;
        const nextTop = box.scrollHeight;
        return () => {
          if (!away.current && !isPageHidden(doc)) box.scrollTop = nextTop;
        };
      };
      watch.current = {
        onResize,
        stopBox: observeElementResize(box, onResize),
        output: null,
        stopOutput: null,
      };
    }
    return () => {
      box.removeEventListener("scroll", onScroll);
      watch.current?.stopOutput?.();
      watch.current?.stopBox();
      watch.current = null;
    };
  }, [ref, following]);
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box || !following) return;
    const current = watch.current;
    const refNode = outputRef.current;
    const output =
      refNode && refNode.isConnected && box.contains(refNode) ? refNode : box.querySelector(".cv-shell__output");
    if (current && output !== current.output) {
      current.stopOutput?.();
      current.stopOutput = output ? observeElementResize(output, current.onResize) : null;
      current.output = output;
    }
    if (!away.current) {
      if (isPageHidden(box.ownerDocument)) {
        pendingFollow.current = true;
      } else {
        pendingFollow.current = false;
        box.scrollTop = box.scrollHeight;
      }
    }
  }, [ref, outputRef, content, following]);
}
