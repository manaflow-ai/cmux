// The Artifacts page: what agents saved and synced (artifacts, memories, notes) as a keyboard-first
// tree (ui/Tree), the chosen file's preview and its history. HTML previews draw in a scriptless,
// sandboxed srcdoc, as the agent pane's passive artifacts do, so a saved document can never reach
// the page, its bridge or the network. Choosing a revision shows its change against its parent.
import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { useAutoRetry } from "../../agent-session/acpmux/autoRetry";
import { galleryArtifactDocument } from "../../agent-session/acpmux/conversation/artifactSandbox";
import { useStableHandlers } from "../../agent-session/acpmux/stableHandlers";
import { FileIcon } from "../../file-icons";
import { SignInButton } from "../../ui/SignInButton";
import { SplitEdge } from "../../ui/SplitEdge";
import { Tree, useTreeLineCache, type TreeLine } from "../../ui/Tree";
import type { Strings } from "../shared/i18n";
import { DiffLines, diffModel } from "./DiffLines";
import { TextPreview } from "./TextPreview";
import { splitTextLines, TEXT_WINDOW_LINES } from "./virtualCopy";
import { lineHunks } from "./lineDiff";
import { textOf, type ArtifactsFailure, type ArtifactsSnapshot, type ArtifactsStore } from "./store";
import { SIGNED_OUT, type ArtifactCommit, type ArtifactFile } from "./types";
import { compareLocale } from "../../ui/compareLocale";
import { intl } from "../../ui/intl";

export function ArtifactsPage({ store, strings }: { store: ArtifactsStore; strings: Strings }) {
  const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const { t } = strings;
  // A tree that failed to read is read again on its own (Leo, 2026-11-22: a "try again" is a vacuous
  // decision); while a read is in flight the failure stretch goes on, so the quiet line counts from the
  // first failure. Signed out waits for the person's Sign In instead (the auth watch reads again).
  const signedOut = snapshot.failure?.code === SIGNED_OUT;
  const treeFailed = snapshot.status === "failed" && !signedOut ? (snapshot.failure ?? true) : false;
  const { stillTrying } = useAutoRetry(treeFailed, () => void store.start(), {
    busy: snapshot.status === "loading",
  });
  if (snapshot.status === "unavailable") return <p className="artifacts-message">{t("artifacts.page.unavailable")}</p>;
  if (snapshot.status === "failed" && signedOut)
    return (
      <div className="artifacts-message" role="alert">
        <p>{snapshot.failure?.message ?? t("artifacts.page.signIn")}</p>
        <SignInButton label={t("artifacts.page.signIn")} onSignIn={() => void store.signIn()} />
      </div>
    );
  // Asking again after a failure: nothing at first, then one quiet line with no button.
  if (stillTrying) return <p className="artifacts-message artifacts-muted">{t("artifacts.page.stillLoading")}</p>;
  if (snapshot.status === "failed") return <p className="artifacts-message artifacts-muted" aria-busy="true" />;
  if (snapshot.status === "idle" || snapshot.status === "loading")
    return <p className="artifacts-message artifacts-muted">{t("artifacts.page.loading")}</p>;
  if (snapshot.status === "empty")
    return <p className="artifacts-message artifacts-muted">{t("artifacts.page.empty")}</p>;
  return (
    <div className="artifacts">
      <aside className="artifacts-side">
        <header className="artifacts-header">
          <h1 className="artifacts-title">{t("artifacts.page.title")}</h1>
        </header>
        <FileTree snapshot={snapshot} store={store} strings={strings} />
        {/* Its line is the split's divider and drags as one (ui/SplitEdge.tsx); the grid reads the width. */}
        <SplitEdge
          side="end"
          property="--artifacts-side-width"
          storageKey="cmux.artifacts.side.width"
          min={180}
          max={640}
          on="parent"
        />
      </aside>
      <section className="artifacts-main">
        <header className="artifacts-header">
          <span className="artifacts-path selectable">{snapshot.selected ?? t("artifacts.file.choose")}</span>
        </header>
        <Preview snapshot={snapshot} store={store} strings={strings} />
        <History snapshot={snapshot} store={store} strings={strings} />
      </section>
    </div>
  );
}

/** Every folder of `paths`, so the tree opens fully at first. */
function foldersOf(paths: readonly string[]): Set<string> {
  const folders = new Set<string>();
  for (let i = 0; i < paths.length; i += 1) {
    const path = paths[i]!;
    for (let slash = path.indexOf("/"); slash >= 0; slash = path.indexOf("/", slash + 1)) {
      folders.add(path.slice(0, slash));
    }
  }
  return folders;
}

const HTML_CONTENT_TYPE_RE = /^text\/html\b/i;
const HTML_PATH_RE = /\.html?$/i;
const COMMIT_TIME_OPTIONS: Intl.DateTimeFormatOptions = { dateStyle: "medium", timeStyle: "short" };
const ROW_STYLE_CACHE = new Map<number, { readonly paddingInlineStart: number }>();

function artifactRowStyle(item: { depth: number }): { readonly paddingInlineStart: number } {
  const cached = ROW_STYLE_CACHE.get(item.depth);
  if (cached) return cached;
  const style = { paddingInlineStart: 8 + item.depth * 14 };
  if (ROW_STYLE_CACHE.size < 64) ROW_STYLE_CACHE.set(item.depth, style);
  return style;
}

function FileTree({
  snapshot,
  store,
  strings,
}: {
  snapshot: ArtifactsSnapshot;
  store: ArtifactsStore;
  strings: Strings;
}) {
  const { paths, selected } = snapshot;
  const [expanded, setExpanded] = useState(() => foldersOf(paths));
  const [trackedSelected, setTrackedSelected] = useState(selected);
  const [focused, setFocused] = useState(selected);
  if (trackedSelected !== selected) {
    setTrackedSelected(selected);
    if (focused !== selected) setFocused(selected);
  }
  // A refresh opens only folders it had not seen, so ones the person closed stay closed.
  const seenRef = useRef<Set<string> | null>(null);
  const lastPathsRef = useRef<readonly string[] | null>(null);
  useLayoutEffect(() => {
    if (seenRef.current === null) {
      seenRef.current = foldersOf(paths);
      lastPathsRef.current = paths;
      return;
    }
    if (lastPathsRef.current === paths) return;
    lastPathsRef.current = paths;
    const seen = seenRef.current;
    let fresh: string[] | undefined;
    for (let i = 0; i < paths.length; i += 1) {
      const path = paths[i]!;
      for (let slash = path.indexOf("/"); slash >= 0; slash = path.indexOf("/", slash + 1)) {
        const folder = path.slice(0, slash);
        if (!seen.has(folder)) {
          seen.add(folder);
          if (!fresh) fresh = [];
          fresh.push(folder);
        }
      }
    }
    if (!fresh) return;
    const added = fresh;
    setExpanded((current) => {
      const next = new Set(current);
      for (let i = 0; i < added.length; i += 1) next.add(added[i]!);
      return next;
    });
  }, [paths]);
  // Focused row follows store selection synchronously during render above.
  const files = useMemo(() => new Set(paths), [paths]);
  // Children by folder, folders before files, each sorted by name: once per listing, not per expand.
  const children = useMemo(() => {
    const byFolder = new Map<string, { name: string; path: string; folder: boolean }[]>();
    const known = new Set<string>();
    for (let p = 0; p < paths.length; p += 1) {
      const fullPath = paths[p]!;
      let parent = "";
      let start = 0;
      while (true) {
        const slash = fullPath.indexOf("/", start);
        const isFolder = slash >= 0;
        const name = isFolder ? fullPath.slice(start, slash) : fullPath.slice(start);
        const child = isFolder ? fullPath.slice(0, slash) : fullPath;
        if (!known.has(child)) {
          known.add(child);
          let list = byFolder.get(parent);
          if (!list) {
            list = [];
            byFolder.set(parent, list);
          }
          list.push({ name, path: child, folder: isFolder });
        }
        if (!isFolder) break;
        parent = child;
        start = slash + 1;
      }
    }
    for (const list of byFolder.values())
      list.sort((a, b) => Number(b.folder) - Number(a.folder) || compareLocale(a.name, b.name));
    return byFolder;
  }, [paths]);
  // Each line keeps its object while its entry and openness are the same, so an expand draws the
  // rows it adds, not every row.
  const cache = useTreeLineCache();
  const lines = useMemo(
    () =>
      cache.build((line) => {
        const out: TreeLine[] = [];
        const walk = (folder: string, depth: number) => {
          for (const entry of children.get(folder) ?? []) {
            const open = entry.folder && expanded.has(entry.path);
            out.push(
              line.item(
                { key: entry.path, depth, text: entry.name, expandable: entry.folder, expanded: open },
                [],
                () => (
                  <>
                    <span
                      className={`artifacts-chevron${entry.folder ? "" : " is-leaf"}${open ? " is-open" : ""}`}
                      aria-hidden="true"
                    />
                    {entry.folder ? (
                      <span className="artifacts-folder" aria-hidden="true" />
                    ) : (
                      <FileIcon path={entry.name} />
                    )}
                    <span className="artifacts-name">{entry.name}</span>
                  </>
                ),
              ),
            );
            if (open) walk(entry.path, depth + 1);
          }
        };
        walk("", 0);
        if (snapshot.truncated)
          out.push(
            line.note("truncated", [strings], () => (
              <p className="artifacts-note">{strings.t("artifacts.page.truncated")}</p>
            )),
          );
        return out;
      }),
    [cache, children, expanded, snapshot.truncated, strings],
  );
  const toggle = (path: string, open: boolean) =>
    setExpanded((current) => {
      const next = new Set(current);
      if (open) next.add(path);
      else next.delete(path);
      return next;
    });
  const treeHandlers = useStableHandlers({
    onSelect: (path: string) => {
      setFocused(path);
      if (files.has(path)) void store.select(path);
    },
    onExpand: toggle,
    onActivate: (item: { key: string; expandable?: boolean; expanded?: boolean }) => {
      if (item.expandable) toggle(item.key, !item.expanded);
      else void store.select(item.key);
    },
  });
  return (
    <div className="artifacts-scroll">
      <Tree
        lines={lines}
        selected={focused ?? selected}
        label={strings.t("artifacts.page.title")}
        className="artifacts-tree"
        rowClassName="artifacts-row"
        rowStyle={artifactRowStyle}
        onSelect={treeHandlers.onSelect}
        onExpand={treeHandlers.onExpand}
        onActivate={treeHandlers.onActivate}
      />
    </div>
  );
}

function Preview({
  snapshot,
  store,
  strings,
}: {
  snapshot: ArtifactsSnapshot;
  store: ArtifactsStore;
  strings: Strings;
}) {
  const { file, fileLoading, fileFailure, historyFailure, selected } = snapshot;
  // A file or history read that failed is read again on its own (the same path, keeping what is
  // shown); only one that keeps failing past the deadline says so, in one quiet line.
  const failure = fileFailure ?? historyFailure;
  const { stillTrying } = useAutoRetry(selected && retriable(failure) ? failure : false, () => {
    if (selected) void store.select(selected, true);
  });
  const quiet = stillTrying ? <p className="artifacts-note">{strings.t("artifacts.file.stillLoading")}</p> : null;
  if (fileFailure && !file) return quiet ?? <div className="artifacts-preview artifacts-muted" aria-busy="true" />;
  if (fileLoading || !selected) return <div className="artifacts-preview artifacts-muted" aria-busy={fileLoading} />;
  if (!file) return <div className="artifacts-preview" />;
  return (
    <>
      {/* A reload that failed keeps the file it had on screen; past the deadline one quiet line says so. */}
      {quiet}
      <FileBody file={file} strings={strings} />
    </>
  );
}

/** Whether reading again may clear `failure`: not when signed out (Sign In does) or nothing is there. */
function retriable(failure: ArtifactsFailure | undefined): failure is ArtifactsFailure {
  return !!failure && failure.code !== SIGNED_OUT && failure.code !== "cmux.artifacts.not_found";
}

export function FileBody({ file, strings }: { file: ArtifactFile; strings: Strings }) {
  if (file.tooLarge) return <p className="artifacts-message artifacts-muted">{strings.t("artifacts.file.tooLarge")}</p>;
  const text = textOf(file);
  if (text === undefined)
    return <p className="artifacts-message artifacts-muted">{strings.t("artifacts.file.binary")}</p>;
  if (isHtml(file))
    return (
      <iframe
        // A new frame per document: a passive srcdoc frame refuses to be replaced (CEF and WebKit).
        key={`${file.path}@${file.commit}`}
        className="artifacts-preview artifacts-frame"
        title={file.path}
        srcDoc={galleryArtifactDocument(text, "")}
        sandbox=""
        referrerPolicy="no-referrer"
      />
    );
  return <FileText key={`${file.path}@${file.commit}`} text={text} />;
}

function FileText({ text }: { text: string }) {
  const { lines, trailingNewline } = useMemo(() => splitTextLines(text), [text]);
  if (lines.length <= TEXT_WINDOW_LINES)
    return <pre className="artifacts-preview artifacts-text selectable">{text}</pre>;
  return <TextPreview lines={lines} trailingNewline={trailingNewline} />;
}

function isHtml(file: ArtifactFile): boolean {
  return HTML_CONTENT_TYPE_RE.test(file.contentType) || HTML_PATH_RE.test(file.path);
}

function History({
  snapshot,
  store,
  strings,
}: {
  snapshot: ArtifactsSnapshot;
  store: ArtifactsStore;
  strings: Strings;
}) {
  const { history, historyFailure, selectedCommit, diff } = snapshot;
  // One function for every render: a revision's row draws again only when its own props change.
  const handlers = useStableHandlers({ onChoose: (commit: ArtifactCommit) => void store.selectCommit(commit) });
  if (!snapshot.selected || snapshot.fileLoading) return null;
  // At most HISTORY_LIMIT revisions (store.ts), so every row mounts; each is memoized on its own
  // revision, whether it is chosen and its change, so choosing one draws the two rows it moves between.
  return (
    <section className="artifacts-history" aria-label={strings.t("artifacts.history.title")}>
      <h2 className="artifacts-history-title">{strings.t("artifacts.history.title")}</h2>
      {historyFailure ? (
        // Read again on its own with the file (Preview); signed out or missing says the owner's words.
        retriable(historyFailure) ? null : (
          <p className="artifacts-muted">{failureText(historyFailure, strings)}</p>
        )
      ) : history.length === 0 ? (
        <p className="artifacts-muted">{strings.t("artifacts.history.none")}</p>
      ) : null}
      <ol className="artifacts-commits">
        {history.map((commit) => {
          const active = commit.sha === selectedCommit;
          return (
            <CommitRow
              key={commit.sha}
              commit={commit}
              active={active}
              diff={active && diff?.sha === commit.sha ? diff : undefined}
              strings={strings}
              onChoose={handlers.onChoose}
            />
          );
        })}
      </ol>
    </section>
  );
}

const CommitRow = memo(function CommitRow({
  commit,
  active,
  diff,
  strings,
  onChoose,
}: {
  commit: ArtifactCommit;
  active: boolean;
  /** The chosen revision's change, once read; only the chosen row has one. */
  diff: ArtifactsSnapshot["diff"];
  strings: Strings;
  onChoose: (commit: ArtifactCommit) => void;
}) {
  return (
    <li className={`artifacts-commit${active ? " is-active" : ""}`}>
      <button type="button" className="artifacts-commit-button" aria-pressed={active} onClick={() => onChoose(commit)}>
        <span className="artifacts-commit-message">{commit.message}</span>
        <time className="artifacts-muted" dateTime={new Date(commit.time).toISOString()}>
          {formatTime(commit.time, strings.language)}
        </time>
        <span className="artifacts-trailers artifacts-muted">{trailers(commit)}</span>
      </button>
      {diff ? (
        diff.unavailable ? (
          <p className="artifacts-note">{strings.t("artifacts.file.binary")}</p>
        ) : (
          <Change before={diff.before} after={diff.after} strings={strings} />
        )
      ) : null}
    </li>
  );
});

/** The revision's change to the file, as unified lines with a little context; only those near the
 *  viewport mount (DiffLines.tsx). */
function Change({ before, after, strings }: { before?: string; after: string; strings: Strings }) {
  const model = useMemo(() => diffModel(lineHunks(before ?? "", after)), [before, after]);
  if (model.lines.length === 0) return <p className="artifacts-note">{strings.t("artifacts.history.unchanged")}</p>;
  return <DiffLines model={model} noNewline={strings.t("artifacts.history.noNewline")} />;
}

/** Who saved a revision: its harness, machine and session, as the saver gave them. */
function trailers(commit: ArtifactCommit): string {
  const { harness, machine, session } = commit.trailers;
  let out = "";
  if (harness) out = harness;
  if (machine) out = out ? `${out} · ${machine}` : machine;
  if (session) out = out ? `${out} · ${session}` : session;
  return out || commit.authorName;
}

function formatTime(time: number, language: string): string {
  return intl.DateTimeFormat(language, COMMIT_TIME_OPTIONS).format(time);
}

/** The app's own words for a failure (it words them in the person's language), else the page's. */
function failureText(failure: ArtifactsFailure | undefined, strings: Strings): string {
  return failure?.message ?? strings.t("artifacts.history.none");
}
