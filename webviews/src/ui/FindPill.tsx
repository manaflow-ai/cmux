// The find pill: the web twin of the native FindPillView (CmuxNextDesign/FindPill), so every
// Cmd-F bar in a page (Find in Chat, Find in Diff) is the same Liquid Glass capsule as the
// terminal's and the browser's (findPill.css carries FindPillMetrics' numbers). It only draws and
// reports; its surface owns the search. Enter and Cmd-G step to the next match, Shift-Enter and
// Shift-Cmd-G to the previous one, Escape closes; an IME composition keeps its own keys.
import type { KeyboardEvent, PointerEvent as ReactPointerEvent, ReactNode, Ref } from "react";
import "./findPill.css";

/** The icons a pill draws, from the host's icon set (the native pill's four). */
export type FindPillIconRole = "search" | "previous" | "next" | "close";

export type FindPillLabels = {
  /** The field's placeholder and accessible name. */
  placeholder: string;
  previous: string;
  next: string;
  close: string;
  /** The match-case toggle's name; absent where the search cannot match case (no toggle). */
  matchCase?: string;
  /** The whole-word and regex toggles' names (terminal history find); absent: no toggle. */
  wholeWord?: string;
  regex?: string;
};

/** The replace row (the code editor's Replace, Opt-Cmd-F). */
export type FindPillReplace = {
  /** The row shows. */
  open: boolean;
  value: string;
  onChange: (value: string) => void;
  onReplace: () => void;
  onReplaceAll: () => void;
  /** The chevron before the field shows or hides the row; absent: no chevron. */
  onToggle?: () => void;
  labels: { field: string; replace: string; replaceAll: string; toggle: string };
  inputRef?: Ref<HTMLInputElement>;
};

export type FindPillProps = {
  query: string;
  onQueryChange: (query: string) => void;
  /** "2 of 3", "No matches", or empty while there is no query. */
  status: string;
  /** Nothing matched: the status reads in the danger ink. */
  noMatches: boolean;
  /** The chevrons work (something matched). */
  canStep: boolean;
  onNext: () => void;
  onPrevious: () => void;
  onClose: () => void;
  labels: FindPillLabels;
  icon: (role: FindPillIconRole) => ReactNode;
  matchCase?: boolean;
  onMatchCaseChange?: (matchCase: boolean) => void;
  wholeWord?: boolean;
  onWholeWordChange?: (wholeWord: boolean) => void;
  regex?: boolean;
  onRegexChange?: (regex: boolean) => void;
  inputRef?: Ref<HTMLInputElement>;
  /** Cmd-G in the field steps (default); false where a document-level handler already does. */
  commandGSteps?: boolean;
  /** Where the search can also replace (the code editor). */
  replace?: FindPillReplace;
  /** Ids kept for callers that address the parts (tests, keyboard scopes). */
  ids?: { root?: string; field?: string; count?: string };
  className?: string;
  /** The pill on the App's own transient glass under the page (glass/hostGlass.ts: level popover, role toast),
   *  as the native find pill; false keeps the page's glass. Find in Chat reads the find-glass experiment
   *  (`experiments.findGlass`, off by default). */
  hostGlass?: boolean;
};

function markPress(event: ReactPointerEvent<HTMLButtonElement>) {
  if (event.button !== 0) return;
  event.currentTarget.dataset.pressActive = "true";
}

function clearPress(event: ReactPointerEvent<HTMLButtonElement>) {
  delete event.currentTarget.dataset.pressActive;
}

const pressFeedback = {
  onPointerDown: markPress,
  onPointerUp: clearPress,
  onPointerCancel: clearPress,
  onPointerLeave: clearPress,
};

export function FindPill(props: FindPillProps) {
  const { labels, icon, ids } = props;
  const onKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    // Candidate acceptance/cancellation belongs to the IME. WebKit can report only 229 on commit.
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    const commandG =
      props.commandGSteps !== false &&
      event.metaKey &&
      !event.ctrlKey &&
      !event.altKey &&
      event.key.toLowerCase() === "g";
    const enterStep = event.key === "Enter" && !event.metaKey && !event.ctrlKey && !event.altKey;
    if (enterStep || commandG) {
      event.preventDefault();
      event.stopPropagation();
      if (event.shiftKey) props.onPrevious();
      else props.onNext();
    } else if (event.key === "Escape" && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
      event.preventDefault();
      event.stopPropagation();
      props.onClose();
    }
  };
  const toggles = labels.matchCase !== undefined && props.onMatchCaseChange !== undefined;
  const replace = props.replace;
  const toggle = replace?.onToggle ? (
    <button
      type="button"
      className="find-pill__button find-pill__toggle"
      {...pressFeedback}
      aria-label={replace.labels.toggle}
      title={replace.labels.toggle}
      aria-expanded={replace.open}
      onClick={replace.onToggle}
    >
      {icon(replace.open ? "next" : "previous")}
    </button>
  ) : null;
  const findRow = (
    <>
      <span className="find-pill__icon" aria-hidden="true">
        {icon("search")}
      </span>
      <input
        ref={props.inputRef}
        id={ids?.field}
        className="find-pill__field"
        // The app holds the letters typed after Cmd-F until this field has focus (PageInputReadiness.awaitFocus).
        data-cmux-command-focus="find"
        type="search"
        value={props.query}
        placeholder={labels.placeholder}
        aria-label={labels.placeholder}
        autoComplete="off"
        autoCorrect="off"
        autoCapitalize="off"
        spellCheck={false}
        onChange={(event) => props.onQueryChange(event.target.value)}
        onKeyDown={onKeyDown}
      />
      <span
        id={ids?.count}
        className="find-pill__count"
        aria-live="polite"
        data-none={props.noMatches ? "" : undefined}
      >
        {props.status}
      </span>
      <span className="find-pill__separator" aria-hidden="true" />
      {toggles ? (
        <>
          <button
            type="button"
            className="find-pill__button find-pill__button--text"
            {...pressFeedback}
            aria-label={labels.matchCase}
            aria-pressed={props.matchCase ? "true" : "false"}
            onClick={() => props.onMatchCaseChange?.(!props.matchCase)}
          >
            Aa
          </button>
          {labels.wholeWord !== undefined && props.onWholeWordChange ? (
            <button
              type="button"
              className="find-pill__button find-pill__button--text"
              {...pressFeedback}
              aria-label={labels.wholeWord}
              title={labels.wholeWord}
              aria-pressed={props.wholeWord ? "true" : "false"}
              onClick={() => props.onWholeWordChange?.(!props.wholeWord)}
            >
              ab
            </button>
          ) : null}
          {labels.regex !== undefined && props.onRegexChange ? (
            <button
              type="button"
              className="find-pill__button find-pill__button--text"
              {...pressFeedback}
              aria-label={labels.regex}
              title={labels.regex}
              aria-pressed={props.regex ? "true" : "false"}
              onClick={() => props.onRegexChange?.(!props.regex)}
            >
              .*
            </button>
          ) : null}
          <span className="find-pill__separator" aria-hidden="true" />
        </>
      ) : null}
      <button
        type="button"
        className="find-pill__button"
        {...pressFeedback}
        aria-label={labels.previous}
        title={`${labels.previous} (⇧↩)`}
        disabled={!props.canStep}
        onClick={props.onPrevious}
      >
        {icon("previous")}
      </button>
      <button
        type="button"
        className="find-pill__button"
        {...pressFeedback}
        aria-label={labels.next}
        title={`${labels.next} (↩)`}
        disabled={!props.canStep}
        onClick={props.onNext}
      >
        {icon("next")}
      </button>
      <button
        type="button"
        className="find-pill__button"
        {...pressFeedback}
        aria-label={labels.close}
        title={`${labels.close} (Esc)`}
        onClick={props.onClose}
      >
        {icon("close")}
      </button>
    </>
  );
  const onReplaceKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.key === "Enter" && !event.ctrlKey && !event.shiftKey) {
      event.preventDefault();
      event.stopPropagation();
      if (event.metaKey || event.altKey) replace?.onReplaceAll();
      else replace?.onReplace();
    } else if (event.key === "Escape" && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
      event.preventDefault();
      event.stopPropagation();
      props.onClose();
    }
  };
  const hasTerminalToggles =
    toggles &&
    ((labels.wholeWord !== undefined && props.onWholeWordChange !== undefined) ||
      (labels.regex !== undefined && props.onRegexChange !== undefined));
  const widthClass = hasTerminalToggles ? "find-pill--terminal" : toggles || replace ? "find-pill--toggles" : "";
  const rootClass = [
    "find-pill",
    "ui-glass",
    widthClass,
    replace?.open ? "find-pill--replace" : "",
    props.className ?? "",
  ]
    .filter(Boolean)
    .join(" ");
  const onRootKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.key === "Escape" && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
      event.preventDefault();
      event.stopPropagation();
      props.onClose();
    }
  };
  return (
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- HTML <search> landmark intercepts Escape from buttons inside the find pill.
    <search
      id={ids?.root}
      className={rootClass}
      aria-label={labels.placeholder}
      data-host-glass={props.hostGlass ? "popover" : undefined}
      data-host-glass-role={props.hostGlass ? "toast" : undefined}
      data-host-glass-cover={props.hostGlass ? "" : undefined}
      onKeyDown={onRootKeyDown}
    >
      {replace ? (
        <>
          <div className="find-pill__row">
            {toggle}
            {findRow}
          </div>
          {replace.open ? (
            <div className="find-pill__row find-pill__replace">
              <input
                ref={replace.inputRef}
                className="find-pill__field"
                type="text"
                value={replace.value}
                placeholder={replace.labels.field}
                aria-label={replace.labels.field}
                autoComplete="off"
                autoCorrect="off"
                autoCapitalize="off"
                spellCheck={false}
                onChange={(event) => replace.onChange(event.target.value)}
                onKeyDown={onReplaceKeyDown}
              />
              <button
                type="button"
                className="find-pill__button find-pill__button--text find-pill__replace-one"
                {...pressFeedback}
                disabled={!props.canStep}
                onClick={replace.onReplace}
              >
                {replace.labels.replace}
              </button>
              <button
                type="button"
                className="find-pill__button find-pill__button--text find-pill__replace-all"
                {...pressFeedback}
                disabled={!props.canStep}
                onClick={replace.onReplaceAll}
              >
                {replace.labels.replaceAll}
              </button>
            </div>
          ) : null}
        </>
      ) : (
        findRow
      )}
    </search>
  );
}
