// An opened shell call: a "Shell" card with the folder it ran in (a leading `cd ~/wt/lanes/x &&`
// reads as "x" beside the label), Wrap lines and Copy, the command in a block of its own with its
// words in their code colors ("$ grep -nE …", shellHighlight.ts), its output (the end of a long one)
// under it and, when the command failed, its exit code between the two; a caller's `footer` closes the card. Up
// to `OUTPUT_BOX_LINES` lines the output draws whole; past them it scrolls inside a box that tall,
// its bottom edge fading while more lies under it (outputScrollBox.css), never behind a Show all
// button, so a long or streaming output never pushes the transcript down; while the command runs
// the box follows its newest line unless the reader scrolled up. By default the output wraps its long lines down under their start, but a
// table keeps each printed row on its own line, columns aligned, its right edge fading while more
// lies past (blockWrap.ts `outputWraps`); Wrap lines flips every output block the other way.
import { cornerAction } from "./cornerActions";
import { memo, useLayoutEffect, useMemo, useRef, type ReactNode, type RefObject } from "react";
import { useT } from "../i18n";
import { outputWraps, useBlockWrap } from "./blockWrap";
import { Lines, WrapButton } from "./BlockParts";
import { lineCount, OUTPUT_BOX_LINES, OUTPUT_SCROLL_BOX, SIDEWAYS_SCROLLER, useSidewaysEdge } from "./blockPartsModel";
import { useLineWindow } from "./lineWindow";
import { commandFolder } from "./commandFolder";
import { CopyButton } from "./CopyButton";
import { menuPartRef } from "./menuParts";
import { moreBelow, useMoreBelowOn } from "./moreBelow";
import { SHELL_ROLE_COLOR, shellTokens } from "./shellHighlight";
import { useOutput } from "./toolOutputModel";
import "./outputScrollBox.css";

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
  /** Never held in a scroll box: every line drawn in the card (a command a permission ask is about). */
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
  // The box caps rows, not printed lines (outputScrollBox.css), so a few wrapped lines that take
  // more rows (one 10,000-character line) scroll the same way.
  const shown = raw;
  const marked = shown.cut || Boolean(cut && shown.shown);
  // `outputTail` returns a suffix, so keep the source line number alongside it. Without this,
  // every memoized chunk appears to start at line zero whenever the live 400-line lineWindow slides.
  const shownStartLine =
    raw.text && shown.shown && shown.shown !== raw.text
      ? raw.text.slice(0, raw.text.length - shown.shown.length).split("\n").length - 1
      : 0;
  // Finished and past its box, it mounts only the lines in the box's view (lineWindow.ts); Find in
  // Chat (`shown.all`) and a card drawn whole mount every line.
  const shownLines = useMemo(() => (shown.shown ? shown.shown.split("\n").length : 0), [shown.shown]);
  const windowed = !live && !whole && !shown.all && shownLines > OUTPUT_BOX_LINES;
  const lineWindow = useLineWindow(body, shownLines, windowed, t("shell.label"), lineCount(shown.shown));
  useSidewaysEdge(body);
  // Following first, so the fade reads where the box ends up, not where it was.
  useFollowEnd(body, shown.shown, live && !whole);
  useMoreBelowOn(body, shown.shown);
  return (
    <div className="cv-shell" id={id} ref={menuPartRef({ command, output: shown.text })}>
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
          {shown.text && <CopyButton text={shown.text} label={t("turn.copy")} />}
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
        className={whole ? "cv-shell__body selectable" : `cv-shell__body ${OUTPUT_SCROLL_BOX} selectable`}
        data-wrap={wrap}
        data-live={live || undefined}
        // oxlint-disable-next-line jsx-a11y/no-noninteractive-tabindex -- focus the scroll box to read it with arrow keys.
        tabIndex={0}
        aria-label={t("handoff.tool_output")}
        data-reserve={reserve || undefined}
        aria-busy={pending || undefined}
        data-perf-budget-allow={shown.all ? "Find in Chat reveals the whole output for search" : undefined}
        {...SIDEWAYS_SCROLLER}
      >
        {marked && (
          <span className="cv-output-cut" aria-hidden="true">
            …
          </span>
        )}
        {shown.shown ? (
          <span className="cv-shell__output">
            <Lines
              text={shown.shown}
              windowed={live && !shown.all}
              startLine={shownStartLine}
              lineWindow={windowed ? lineWindow : undefined}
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

/// While `following`, keeps the box scrolled to its newest line as `content` grows, unless the
/// reader scrolled up from the end; scrolling back to the end follows again. A late reflow (the mono
/// font loading, the pane resizing) grows the content without a scroll, so a resize of the box or
/// of its output pins the end again too. The output span may be a new node after any change (it
/// goes when the output empties), so each change re-aims the observer at the current one. One
/// scroll listener and one ResizeObserver for as long as it follows, and per change of `content`
/// one lookup of the output and one assignment.
function useFollowEnd(ref: RefObject<HTMLElement | null>, content: unknown, following: boolean) {
  const away = useRef(false);
  const watch = useRef<{ resize: ResizeObserver; output: Element | null } | null>(null);
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box || !following) return;
    const onScroll = () => {
      away.current = moreBelow(box);
    };
    box.addEventListener("scroll", onScroll, { passive: true });
    const view = box.ownerDocument.defaultView;
    if (view?.ResizeObserver) {
      const resize = new view.ResizeObserver(() => {
        if (!away.current) box.scrollTop = box.scrollHeight;
      });
      resize.observe(box);
      watch.current = { resize, output: null };
    }
    return () => {
      box.removeEventListener("scroll", onScroll);
      watch.current?.resize.disconnect();
      watch.current = null;
    };
  }, [ref, following]);
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box || !following) return;
    const current = watch.current;
    const output = box.querySelector(".cv-shell__output");
    if (current && output !== current.output) {
      if (current.output) current.resize.unobserve(current.output);
      if (output) current.resize.observe(output);
      current.output = output;
    }
    if (!away.current) box.scrollTop = box.scrollHeight;
  }, [ref, content, following]);
}
