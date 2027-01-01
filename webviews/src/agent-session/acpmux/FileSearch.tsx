import React, { useEffect, useId, useRef, useState, memo, useCallback, useLayoutEffect } from "react";
import {
  failureReason,
  matchRuns,
  OUTSIDE_REPOSITORY,
  readFileSearch,
  type FileMatch,
  type FileSearchSource,
  type Run,
} from "./fileSearchModel";
import { useT } from "./i18n";
import { FileSearchLoading } from "./FileSearchLoading";
import { useScrollEdges } from "../../ui/scrollEdges";
import { useKeyStyleSettings, useListKeys } from "../../ui/useListKeys";
import { focusRoute } from "../../ui/focusRoute";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { scrollActiveMenuRow } from "./scrollActiveMenuRow";

/// How long typing settles before the palette asks again.
// motion-allow: a typing debounce
const SEARCH_DEBOUNCE_MS = 80;

type State =
  | { kind: "idle" }
  | { kind: "searching"; results: FileMatch[] }
  | { kind: "done"; results: FileMatch[]; truncated: boolean }
  | { kind: "failed"; outside?: boolean };

function runFileSearch(search: FileSearchSource, text: string): Promise<unknown> {
  try {
    return Promise.resolve(search(text));
  } catch (error) {
    return Promise.reject(error);
  }
}

/// The "Search files" palette:
/// a field over the transcript that lists the session's files matching what is typed, best
/// first, with the matched characters bold. Arrows move the highlight, Enter picks and Escape
/// closes; picking hands the path back, and the composer mentions it.
export function FileSearch({
  search,
  onPick,
  onClose,
  debounceMs = SEARCH_DEBOUNCE_MS,
}: {
  search: FileSearchSource;
  onPick(path: string): void;
  onClose(): void;
  /// Tests shorten it.
  debounceMs?: number;
}) {
  const t = useT();
  const [query, setQuery] = useState("");
  const [state, setState] = useState<State>({ kind: "idle" });
  const [active, setActive] = useState(0);
  const field = useRef<HTMLInputElement>(null);
  const root = useRef<HTMLDialogElement>(null);
  const listId = useId();
  const listEdges = useScrollEdges();
  // Only the newest request's answer lands; an older one that resolves late is dropped.
  const generation = useRef(0);

  const onCloseRef = useRef(onClose);
  useLayoutEffect(() => {
    onCloseRef.current = onClose;
  }, [onClose]);

  useEffect(() => {
    field.current?.focus();
    const away = (event: PointerEvent) => {
      if (!root.current?.contains(event.target as Node)) onCloseRef.current();
    };
    document.addEventListener("pointerdown", away);
    const requests = generation;
    return () => {
      document.removeEventListener("pointerdown", away);
      // A request still in flight answers into a closed palette; its answer is dropped.
      requests.current++;
    };
  }, []);

  useEffect(() => {
    const ask = ++generation.current;
    const text = query.trim();
    if (!text) {
      setState({ kind: "idle" });
      setActive(0);
      return;
    }
    setState((current) => ({
      kind: "searching",
      results: current.kind === "done" || current.kind === "searching" ? current.results : [],
    }));
    const start = Date.now();
    const dueAt = start + debounceMs;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const run = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      runFileSearch(search, text).then(
        (reply) => {
          if (ask !== generation.current) return;
          const result = readFileSearch(reply);
          setState(
            result ? { kind: "done", results: result.results, truncated: !!result.truncated } : { kind: "failed" },
          );
          setActive(0);
        },
        (error: unknown) => {
          if (ask === generation.current)
            setState({ kind: "failed", outside: failureReason(error) === OUTSIDE_REPOSITORY });
        },
      );
    };
    const arm = (now: number, initial: boolean) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (!initial && left <= 0) {
        run();
        return;
      }
      // timeout: typing debounce before querying files; hibernates while hidden.
      timer = setTimeout(
        () => {
          timer = undefined;
          run();
        },
        Math.max(0, left),
      );
    };
    if (!isPageHidden()) arm(start, true);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(Date.now(), false);
      });
    }
    return () => {
      done = true;
      clear();
      unsubscribe();
    };
  }, [query, search, debounceMs]);

  const results = state.kind === "done" || state.kind === "searching" ? state.results : [];
  const selected = Math.min(active, Math.max(results.length - 1, 0));
  useLayoutEffect(() => {
    if (results.length === 0) return;
    return scrollActiveMenuRow(root.current, `${listId}-${selected}`);
  }, [results.length, listId, selected]);
  const pick = (match: FileMatch | undefined) => {
    if (match) onPick(match.path);
  };
  // The rows' press handler is stable (a memoized row must not re-render for a new closure); it
  // reads the latest onPick when it runs.
  const onPickRef = useRef(onPick);
  useLayoutEffect(() => {
    onPickRef.current = onPick;
  });
  const pickPath = useCallback((path: string) => onPickRef.current(path), []);

  // `app.keyStyle`. The field keeps its typing: Emacs' Ctrl-N/P move the highlight, and Vim's Esc
  // (Emacs' Ctrl-G) gives the keyboard to the results, where j/k, gg/G and l or Return move and
  // pick, / goes back to the field and Esc closes, as the field's Esc does.
  const takesKeys = useKeyStyleSettings().keyStyle !== "standard";
  const styleKeys = useListKeys({
    onCommand: (command, event) => {
      const inField = event.target === field.current;
      const count = results.length;
      if (command === "list.next" || command === "list.previous") {
        if (count > 0) setActive((selected + (command === "list.next" ? 1 : -1) + count) % count);
        return;
      }
      if (command === "list.leave") {
        const list = root.current?.ownerDocument.getElementById(listId);
        if (!inField || !list || count === 0) return false;
        focusRoute(list, "person", "key style list key", { preventScroll: true });
        return;
      }
      if (inField) return false;
      if (command === "list.first" || command === "list.last")
        setActive(command === "list.first" ? 0 : Math.max(0, count - 1));
      else if (command === "list.open") pick(results[selected]);
      else if (command === "list.search") focusRoute(field.current, "person", "key style list key");
      else return false;
    },
  });

  const keyDown = (event: React.KeyboardEvent) => {
    // Keys that commit or cancel an input method's text belong to it, not the palette.
    if (event.nativeEvent.isComposing || event.keyCode === 229) return;
    styleKeys(event);
    if (event.defaultPrevented) return;
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    if (event.key === "Tab") {
      // Closing hands focus back to the prompt; Tab's own move would carry it past.
      event.preventDefault();
      event.stopPropagation();
      onClose();
      return;
    }
    if (event.shiftKey) return;
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      onClose();
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      if (results.length > 0)
        setActive((selected + (event.key === "ArrowDown" ? 1 : -1) + results.length) % results.length);
    } else if (event.key === "Enter") {
      event.preventDefault();
      event.stopPropagation();
      // While a newer query is out, the highlighted row on screen is still what Enter picks.
      pick(results[selected]);
    }
  };

  const note =
    state.kind === "idle"
      ? t("files.hint")
      : state.kind === "failed"
        ? state.outside
          ? t("files.outside")
          : t("files.failed")
        : state.kind === "searching" && results.length === 0
          ? t("files.searching")
          : state.kind === "done" && results.length === 0
            ? t("files.none")
            : undefined;

  return (
    <dialog
      ref={root}
      open
      className="acpmux-file-search ui-glass ui-glass-floats ui-glass-transient"
      aria-label={t("files.search")}
    >
      <input
        ref={field}
        type="text"
        // A combobox that owns the result list: the role carries aria-expanded and aria-controls.
        // oxlint-disable-next-line jsx-a11y/no-redundant-roles
        role="combobox"
        aria-label={t("files.search")}
        aria-expanded={results.length > 0}
        aria-controls={listId}
        aria-autocomplete="list"
        aria-activedescendant={results.length > 0 ? `${listId}-${selected}` : undefined}
        placeholder={t("files.search")}
        value={query}
        spellCheck={false}
        autoComplete="off"
        onChange={(event) => {
          setQuery(event.target.value);
          setActive(0);
        }}
        onKeyDown={keyDown}
      />
      <div
        ref={listEdges}
        id={listId}
        className="ui-scroll-edge-fade"
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
        role="listbox"
        aria-label={t("files.search")}
        aria-busy={state.kind === "searching"}
        tabIndex={takesKeys ? -1 : undefined}
        onKeyDown={keyDown}
      >
        {state.kind === "searching" && results.length === 0 && <FileSearchLoading />}
        {results.map((match, index) => (
          <FileResultRow
            key={match.path}
            match={match}
            index={index}
            id={`${listId}-${index}`}
            selected={index === selected}
            onHover={setActive}
            onPick={pickPath}
          />
        ))}
      </div>
      {note && (
        <output className={state.kind === "searching" ? "acpmux-file-loading-note" : "acpmux-file-note"}>{note}</output>
      )}
      {state.kind === "done" && state.truncated && results.length > 0 && (
        <output className="acpmux-file-note">{t("files.more", { count: results.length })}</output>
      )}
    </dialog>
  );
}

function runs(parts: Run[]) {
  return parts.map((part, index) => (part.matched ? <b key={index}>{part.text}</b> : part.text));
}

/// One result row. Memoized with stable props, so a hover re-renders only the two rows it moved
/// between and a key that keeps the results re-renders none.
const FileResultRow = memo(function FileResultRow({
  match,
  index,
  id,
  selected,
  onHover,
  onPick,
}: {
  match: FileMatch;
  index: number;
  id: string;
  selected: boolean;
  onHover(index: number): void;
  onPick(path: string): void;
}) {
  const { dir, name } = matchRuns(match.path, match.matches);
  return (
    <div
      id={id}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
      role="option"
      tabIndex={-1}
      aria-selected={selected}
      className={`acpmux-file-result${selected ? " acpmux-menu-active" : ""}`}
      onPointerMove={() => onHover(index)}
      onMouseDown={(event) => {
        if (event.button !== 0) return;
        event.preventDefault();
        onPick(match.path);
      }}
    >
      <span className="acpmux-file-name">{runs(name)}</span>
      {dir.length > 0 && <span className="acpmux-file-dir">{runs(dir)}</span>}
    </div>
  );
});
