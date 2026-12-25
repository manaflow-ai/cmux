// The markdown editor page (plans/cmux-next/diff-host.md S6). State lives in `MarkdownStore`; this
// file renders it: a toolbar (file, save status, rich text or source), the conflict banner, and the
// editor or the source text. The editor mounts through a callback ref. Cmd/Ctrl chords (Cmd-S)
// come from the app's key dispatcher as page commands, never from page key handlers.
import { observeElementResize } from "../../ui/sharedResizeObserver";
import {
  lazy,
  Suspense,
  useEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type ChangeEvent,
  type KeyboardEvent,
  type ReactNode,
} from "react";
import type { Strings } from "../shared/i18n";
import { useAutoRetry } from "../../agent-session/acpmux/autoRetry";
import { Toolbar, ToolbarButton, ToolbarGroup, ToolbarToggleGroup } from "../../ui/Toolbar";
import type { EditorFind } from "../editor/editorFind";
import { MarkdownFindBar } from "./MarkdownFindBar";
import type { Outline } from "./outline";
import { OutlineRail } from "./OutlineRail";
import type { LinkOverlays } from "./overlays";
import type { DiagramLightboxStore } from "./diagramLightboxStore";
import { DiagramLightboxHost } from "./DiagramLightbox";
import { L } from "./strings";
import type { MarkdownReadOnlyReason } from "./host";
import type { MarkdownMode, MarkdownStore } from "./store";
import type { ReadingSettingsActions } from "./ReadingSettings";
import { toolbarFileLabel } from "./toolbarFile";

/** The note that says why a file is read only. */
const READ_ONLY_NOTE: Record<MarkdownReadOnlyReason, string> = {
  outside: L.readOnlyOutside,
  encoding: L.readOnlyEncoding,
  binary: L.readOnlyBinary,
  permission: L.readOnlyPermission,
  transcript: L.readOnlyTranscript,
};

// The hover card and link popover load after the page (their Base UI parts are not on the open path).
const LinkOverlayHost = lazy(() => import("./linkOverlays").then((module) => ({ default: module.LinkOverlayHost })));
// The Reading Settings popover loads on its first open.
const ReadingSettings = lazy(() => import("./ReadingSettings").then((module) => ({ default: module.ReadingSettings })));

/**
 * Keeps `--md-pane-width` on the pane (`.md-scroll`) at its width without its scrollbar: the wide
 * table breakout (styles.css) reaches to it. It replaced a size container (`container-type`, 100cqw),
 * which laid out the whole document on every keystroke (90 ms at 10,000 lines). Written when the
 * pane mounts, before its first paint, and in the observer's callback, which runs before the paint
 * of the frame that resized it. The pane is not the viewport in a split, so not 100vw.
 */
function paneWidth(element: HTMLElement | null): (() => void) | void {
  if (!element) return;
  const write = (width: number) => element.style.setProperty("--md-pane-width", `${width}px`);
  write(element.clientWidth);
  return observeElementResize(element, (entry) => entry && write(entry.contentRect.width));
}

export interface MarkdownPageProps {
  store: MarkdownStore;
  strings: Strings;
  /** Mounts the rich text editor into its element (and unmounts it on null). */
  editorRef: (element: HTMLDivElement | null) => void;
  /** The page with no file (store phase `empty`): the viewer empty state. */
  emptyState?: () => ReactNode;
  /** The editor's link hover card and popover, rendered here so they share the page's root. */
  overlays?: LinkOverlays;
  /** The link history (the same as the `back` and `forward` page commands). */
  onBack?(): void;
  onForward?(): void;
  /** The Reading Settings popover's writes (no popover button without them). */
  reading?: ReadingSettingsActions;
  /** Run all: the runbook to an agent chat (no button without it, or without shell blocks). */
  onRunAll?(): void;
  /** Find in the document (Cmd-F, the `find` page commands): its pill shows over the document. */
  find?: EditorFind;
  /** The heading outline rail (rich mode, two headings or more). */
  outline?: Outline;
  /** Print or Save as PDF: the rendered document through the system print panel (no button without it). */
  onPrint?(): void;
  /** Zoom/pan lightbox for rendered Mermaid and Vega diagrams. */
  diagramLightbox?: DiagramLightboxStore;
}

export function MarkdownPage({
  store,
  strings,
  editorRef,
  emptyState,
  overlays,
  onBack,
  onForward,
  reading,
  onRunAll,
  find,
  outline,
  onPrint,
  diagramLightbox,
}: MarkdownPageProps) {
  const state = useSyncExternalStore(store.subscribe, store.getState);
  const [readingOpen, setReadingOpen] = useState(false);
  const readingAnchor = useRef<HTMLSpanElement | null>(null);
  const fileSlotRef = useRef<HTMLDivElement | null>(null);
  const { t } = strings;
  // A lost link or a read that failed is read again on its own (Leo, 2026-11-22: a "try again" is a
  // vacuous decision), and at once when the link is back (`linkChanged`). A launch or a daemon restart
  // drops the link for a few seconds, so the page stays blank, and only a failure that lasts the
  // deadline says so, in one quiet line with no button. A file that cannot open at all (not found, too
  // large) says so at once; reading again in the background still opens it once it can.
  const [asking, setAsking] = useState(false);
  const down = state.phase === "disconnected" || state.phase === "failed";
  const { stillTrying } = useAutoRetry(
    down ? state.phase : false,
    () => {
      setAsking(true);
      void store.start().finally(() => setAsking(false));
    },
    { busy: asking },
  );

  if (state.phase === "empty" && emptyState) return emptyState();

  if (state.phase === "failed" && !state.transient)
    return (
      <div className="md-page md-page-message" role="alert">
        <p>{state.failure ?? t(L.failed)}</p>
      </div>
    );

  if (down)
    return (
      <output className="md-page md-page-message" aria-busy={!stillTrying}>
        {stillTrying ? (
          <p>{state.phase === "disconnected" ? t(L.disconnected) : (state.failure ?? t(L.stillOpening))}</p>
        ) : null}
      </output>
    );

  // A followed link names its file at once and says it is loading (zero-latency rule a); a file
  // that did not open says so in the same place.
  const status = state.navigating
    ? t(L.loading)
    : state.navigationFailed
      ? t(L.failed)
      : state.readOnly
        ? t(L.readOnly)
        : t({ saved: L.saved, edited: L.edited, saving: L.saving, failed: L.statusFailed }[state.status]);
  const readOnlyNote = state.readOnlyReason ? t(READ_ONLY_NOTE[state.readOnlyReason]) : undefined;
  const modes: MarkdownMode[] = ["rich", "source"];
  const fileLabel = toolbarFileLabel(
    state.config,
    { loading: state.phase === "loading", navigating: state.navigating },
    t(L.loading),
  );

  const showStatus =
    state.phase === "ready" &&
    (state.navigating != null || state.navigationFailed != null || state.readOnly || state.status !== "saved");
  const canRename =
    state.phase === "ready" && !state.readOnly && !state.conflict && state.navigating == null && state.config != null;
  const currentFileName = state.config?.path.split("/").filter(Boolean).pop() ?? "";
  const shownFileLabel = fileLabel ?? (canRename ? currentFileName : "");

  return (
    <div
      className="md-page"
      data-mode={state.mode}
      data-status={state.status}
      data-read-only={state.readOnly}
      data-navigating={state.navigating != null || undefined}
    >
      <header className="md-toolbar-host">
        <Toolbar className="md-toolbar" label={t(L.toolbarLabel)}>
          {/* The native omnibar's Back and Forward stand in for these when it is above the page. */}
          {!state.config?.omnibar && (state.canBack || state.canForward) ? (
            <ToolbarGroup>
              <ToolbarButton
                className="md-history-button"
                label={t(L.back)}
                tooltip={false}
                disabled={!state.canBack}
                onPress={onBack}
              >
                ‹
              </ToolbarButton>
              <ToolbarButton
                className="md-history-button"
                label={t(L.forward)}
                tooltip={false}
                disabled={!state.canForward}
                onPress={onForward}
              >
                ›
              </ToolbarButton>
            </ToolbarGroup>
          ) : null}
          <div ref={fileSlotRef} className="md-file-slot">
            {canRename && shownFileLabel ? (
              <InlineFileRename
                name={shownFileLabel}
                label={t(L.renameFile)}
                slotRef={fileSlotRef}
                onRename={(nextName) => store.rename(nextName)}
              />
            ) : (
              <span className="md-file">{shownFileLabel}</span>
            )}
          </div>
          {showStatus ? (
            <span
              className={`md-status md-status-${state.readOnly ? "read-only" : state.status}`}
              // tooltip-allow: why the file is read-only or failed to save
              title={state.readOnly ? readOnlyNote : state.status === "failed" ? t(L.saveFailed) : undefined}
              aria-live="polite"
            >
              {status}
            </span>
          ) : null}
          {/* The editor says after each load whether its document has a runnable block, never per
              keystroke: a block typed into the open document counts from the next load. */}
          {onRunAll && state.runnable && state.phase === "ready" && state.mode === "rich" ? (
            <ToolbarButton className="md-run-all-button" label={t(L.runAllTitle)} onPress={onRunAll}>
              {t(L.runAll)}
            </ToolbarButton>
          ) : null}
          <ToolbarToggleGroup
            className="md-mode"
            label={t(L.modeLabel)}
            value={state.mode}
            options={modes.map((mode) => ({ value: mode, label: t(mode === "rich" ? L.rich : L.source) }))}
            onValueChange={(mode) => store.setMode(mode as MarkdownMode)}
          />
          {reading ? (
            <span className="md-reading-anchor" ref={readingAnchor}>
              <ToolbarButton
                className="md-reading-button"
                label={t(L.readingButton)}
                pressed={readingOpen}
                onPress={() => setReadingOpen((open) => !open)}
              >
                Aa
              </ToolbarButton>
            </span>
          ) : null}
        </Toolbar>
      </header>
      {reading && readingOpen ? (
        <Suspense fallback={null}>
          <ReadingSettings
            open={readingOpen}
            onOpenChange={setReadingOpen}
            anchor={readingAnchor.current}
            settings={state.look.settings}
            strings={strings}
            actions={reading}
            onPrint={onPrint && state.phase === "ready" && state.mode === "rich" ? onPrint : undefined}
          />
        </Suspense>
      ) : null}
      {state.conflict ? (
        <div className="md-banner" role="alert">
          <span>{t(state.conflict.deleted ? L.conflictDeleted : L.conflictChanged)}</span>
          {state.conflict.deleted ? null : (
            // retry-prompt-ok: reading the file from disk again discards the person's unsaved edits; Keep Mine is the other answer.
            <button type="button" className="md-button" onClick={() => store.reloadFromDisk()}>
              {t(L.reload)}
            </button>
          )}
          <button type="button" className="md-button md-button-primary" onClick={() => void store.keepMine()}>
            {t(L.keep)}
          </button>
        </div>
      ) : null}
      {state.readOnly && readOnlyNote && state.phase === "ready" ? <div className="md-note">{readOnlyNote}</div> : null}
      {state.unavailable && state.phase === "ready" ? <output className="md-note">{state.unavailable}</output> : null}
      {find ? (
        <div className="md-find-host">
          <MarkdownFindBar find={find} strings={strings} />
        </div>
      ) : null}
      <div className="md-body">
        {outline && state.mode === "rich" && state.phase === "ready" ? (
          <OutlineRail outline={outline} strings={strings} />
        ) : null}
        <main className="md-scroll" ref={paneWidth}>
          <div className="md-doc selectable" ref={editorRef} hidden={state.mode !== "rich"} />
          {state.mode === "source" ? (
            <SourceEditor
              key={state.revision}
              value={state.source}
              readOnly={state.readOnly}
              label={t(L.source)}
              onChange={(text) => store.setSource(text)}
            />
          ) : null}
        </main>
      </div>
      {overlays ? (
        <Suspense fallback={null}>
          <LinkOverlayHost overlays={overlays} />
        </Suspense>
      ) : null}
      {diagramLightbox ? <DiagramLightboxHost store={diagramLightbox} strings={strings} /> : null}
    </div>
  );
}

function InlineFileRename({
  name,
  label,
  slotRef,
  onRename,
}: {
  name: string;
  label: string;
  slotRef: { current: HTMLElement | null };
  onRename(nextName: string): Promise<{ ok: true; path: string } | { ok: false; error: string }>;
}) {
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState(name);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [prevName, setPrevName] = useState(name);
  const inputRef = useRef<HTMLInputElement | null>(null);
  const generationRef = useRef(0);
  const restoreButtonFocusRef = useRef(false);
  const refocusInputRef = useRef(false);

  // If the file changes while the inline rename input is open, drop the stale edit cleanly.
  if (prevName !== name) {
    setPrevName(name);
    if (editing) setEditing(false);
    setDraft(name);
    setError(null);
    setBusy(false);
  }

  useEffect(() => {
    generationRef.current += 1;
    if (!editing) {
      setDraft(name);
      setError(null);
    }
  }, [name, editing]);

  useEffect(() => {
    if (!editing || !inputRef.current) return;
    const input = inputRef.current;
    input.focus();
    const dot = name.lastIndexOf(".");
    input.setSelectionRange(0, dot > 0 ? dot : name.length);
  }, [editing, name]);

  // Focus the input only after React re-enables it (`disabled={busy}` -> false); calling `.focus()`
  // synchronously after `setBusy(false)` runs against a still-disabled input and drops focus to body.
  useEffect(() => {
    if (!editing || busy || !refocusInputRef.current) return;
    refocusInputRef.current = false;
    inputRef.current?.focus();
  }, [editing, busy, error]);

  useEffect(() => {
    if (editing || !restoreButtonFocusRef.current) return;
    restoreButtonFocusRef.current = false;
    slotRef.current?.querySelector<HTMLButtonElement>(".md-file-button")?.focus();
  }, [editing, slotRef]);

  const cancelEdit = (restoreFocus: boolean) => {
    generationRef.current += 1;
    refocusInputRef.current = false;
    restoreButtonFocusRef.current = restoreFocus;
    setBusy(false);
    setEditing(false);
    setDraft(name);
    setError(null);
  };

  const commit = async (restoreFocus: boolean) => {
    if (busy) return;
    const trimmed = draft.trim();
    if (!trimmed || trimmed === name) {
      cancelEdit(restoreFocus);
      return;
    }
    const gen = ++generationRef.current;
    restoreButtonFocusRef.current = restoreFocus;
    setBusy(true);
    const result = await onRename(trimmed);
    if (generationRef.current !== gen) return;
    setBusy(false);
    if (result.ok) {
      setEditing(false);
      setError(null);
    } else {
      restoreButtonFocusRef.current = false;
      refocusInputRef.current = true;
      setError(result.error);
    }
  };

  const onKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Enter") {
      event.preventDefault();
      void commit(true);
    } else if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      cancelEdit(true);
    }
  };

  if (editing) {
    return (
      <span className="md-file-rename">
        <input
          ref={inputRef}
          type="text"
          className="md-file-input"
          aria-label={label}
          aria-invalid={error ? true : undefined}
          disabled={busy}
          value={draft}
          onChange={(event) => {
            setDraft(event.target.value);
            if (error) setError(null);
          }}
          onKeyDown={onKeyDown}
          onBlur={() => {
            if (error) cancelEdit(false);
            else void commit(false);
          }}
        />
        {error ? (
          <span className="md-file-error" role="alert">
            {error}
          </span>
        ) : null}
      </span>
    );
  }

  return (
    <ToolbarButton
      className="md-file-button"
      label={label}
      tooltip={false}
      onPress={() => {
        setDraft(name);
        setError(null);
        setEditing(true);
      }}
    >
      <span className="md-file-name">{name}</span>
    </ToolbarButton>
  );
}

function SourceEditor({
  value,
  readOnly,
  label,
  onChange,
}: {
  value: string;
  readOnly: boolean;
  label: string;
  onChange(text: string): void;
}) {
  return (
    <textarea
      className="md-source"
      aria-label={label}
      spellCheck={false}
      readOnly={readOnly}
      value={value}
      onChange={(event: ChangeEvent<HTMLTextAreaElement>) => onChange(event.target.value)}
    />
  );
}
