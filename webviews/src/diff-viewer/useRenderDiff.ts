// Owns rendering a diff session: streaming the patch into items, adopting a replacement
// session, the transport's lifetime, deferred hydration and re-languaging after registry changes.
import { parsePatchFiles, preloadHighlighter, processFile, registerCustomTheme } from "@pierre/diffs";
import { useEffect, useRef } from "react";
import { resolveDiffViewerAppearance, type ResolvedDiffViewerAppearance } from "../appearance";
import { resolveDiffPreloadLanguages } from "../diff-language";
import { fileName, type DiffItem, streamPatch, type StreamPatchOptions } from "../diff-stream";
import { DEFERRED_PATCH_KEY, hydrateDeferredFileDiff } from "../deferred-parse";
import { isGeneratedDiffPath } from "../deferred-diffs";
import { shikiThemeFromGhostty } from "../pierre-options";
import { createDiffViewerStatus } from "../status";
import type { DiffViewerLabelResolver } from "../labels";
import type { DiffViewerConfig } from "../types";
import { createDiffTransport, DiffTransportError, type DiffTransport } from "../diff/transport";
import type { DiffSource, DiffTransportConfig, SessionOpened } from "../diff/generated/protocol";
import { diffLanguages } from "../diff-languages/registry";
import { resolveDiffItemLanguage } from "./item-languages";
import {
  type ActiveDiffSession,
  type AdoptedDiffSession,
  closeDiffSession,
  diffSessionRequest,
  isStatusOnlyPayload,
} from "./session";
import { type AppAction, type AppState } from "./state";
import { getInitialFileTreeRowCount } from "./FilesSidebar";
import { withoutImportOnlyHunks } from "./importHunks";
import { markDiffAdopted, markDiffOpen } from "./openTiming";

export const MAX_REGISTERED_CUSTOM_THEME_NAMES = 128;
const registeredCustomThemeNames = new Set<string>();

export function registeredCustomThemeNamesCountForTest(): number {
  return registeredCustomThemeNames.size;
}

export function resetRegisteredCustomThemeNamesForTest(): void {
  registeredCustomThemeNames.clear();
}

/** Errors of a repository on another machine (a Cloud workspace's): `message` is the host's reason. */
export const MACHINE_ERROR_PREFIX = "cmux.diff.machine_";

/**
 * Registers the terminal theme's Shiki themes under their names. The surface calls it before the
 * viewer's first render, so the highlight pool (created on that render, App.tsx) can start its
 * workers while the patch is still on its way; the stream calls it again for a new render.
 */
export function registerDiffViewerThemes(appearance: ResolvedDiffViewerAppearance): void {
  for (const theme of [appearance.themes.light, appearance.themes.dark]) {
    if (!theme.name) continue;
    if (registeredCustomThemeNames.has(theme.name)) {
      registeredCustomThemeNames.delete(theme.name);
      registeredCustomThemeNames.add(theme.name);
      continue;
    }
    if (registeredCustomThemeNames.size >= MAX_REGISTERED_CUSTOM_THEME_NAMES) {
      const oldest = registeredCustomThemeNames.keys().next().value;
      if (oldest !== undefined) registeredCustomThemeNames.delete(oldest);
    }
    registerCustomTheme(theme.name, () => Promise.resolve(shikiThemeFromGhostty(theme, appearance)));
    registeredCustomThemeNames.add(theme.name);
  }
}
/// Re-detects every file's language when the host installs new user languages or overrides.
export function useDiffLanguageChanges(dispatch: React.Dispatch<AppAction>): void {
  useEffect(() => diffLanguages.subscribe(() => dispatch({ type: "relanguage-items" })), [dispatch]);
}

/**
 * What the viewer does around a render besides the items: `prepared` gets the fingerprint of a diff
 * the host precomputed (`SessionOpened.prepared === "warm"`), the freshness check's baseline; and
 * `beforeReplace` runs right before a reconciling render swaps its files in (the viewer takes the
 * reader's place then, to put it back after). `retained` holds the session on screen while a reconcile
 * streams: it stays the active one until the replacement commits, and stays shown if that fails.
 */
export type RenderDiffHooks = {
  retained?: React.MutableRefObject<ActiveDiffSession | null>;
  prepared?: (fingerprint: string | undefined) => void;
  beforeReplace?: () => void;
};

export function useRenderDiff(
  config: DiffViewerConfig,
  transport: DiffTransport | null,
  label: DiffViewerLabelResolver,
  dispatch: React.Dispatch<AppAction>,
  latestState: React.MutableRefObject<AppState>,
  onPatchURL: (url: string) => void,
  activeSessionRef: React.MutableRefObject<ActiveDiffSession | null>,
  closeActiveSession: () => Promise<void>,
  sessionSource: DiffSource | null,
  onResolvedSessionSource: (source: DiffSource) => void,
  renderGeneration: number,
  adoptedSessionRef: React.MutableRefObject<AdoptedDiffSession | null>,
  /** Hide white space as chosen; App changes it only together with a refresh (setOption). */
  hideWhitespace: boolean,
  /** Hide imports as chosen (importHunks.ts); as `hideWhitespace`, it changes with a refresh. */
  hideImports: boolean,
  hooks?: React.MutableRefObject<RenderDiffHooks>,
) {
  useEffect(() => {
    if (isStatusOnlyPayload(config.payload, transport, sessionSource)) {
      return;
    }
    // A soft refresh bumps the generation: the cleanup below closes the
    // superseded session and this effect re-streams in place.
    document.body.dataset.diffRenderGeneration = String(renderGeneration);
    // A reconciling render keeps the files on screen and swaps the new ones in when all have arrived.
    const reconciling = latestState.current.reconciling;
    const retained = hooks?.current.retained;
    // A render that is not a reconcile (a Refresh after one) ends whatever the reconcile kept.
    if (!reconciling && retained?.current) {
      const kept = retained.current;
      retained.current = null;
      if (activeSessionRef.current === kept) void closeActiveSession();
      else if (transport) void closeDiffSession(transport, kept);
    }
    // The replacement's session and patch, made active only when its diff commits, with what its open
    // said about the files (the diff on screen keeps its own until then).
    let replacement: {
      session: ActiveDiffSession;
      patchURL: string;
      generatedPaths: string[];
      whitespaceHidden: boolean;
    } | null = null;
    const commitReplacement = () => {
      const kept = retained?.current;
      if (retained) retained.current = null;
      if (kept && transport && kept !== replacement?.session) void closeDiffSession(transport, kept);
      activeSessionRef.current = replacement?.session ?? null;
      if (replacement) {
        dispatch({ type: "set-generated-paths", paths: replacement.generatedPaths });
        dispatch({ type: "set-whitespace-hidden", hidden: replacement.whitespaceHidden });
        onPatchURL(replacement.patchURL);
      }
      replacement = null;
    };
    const closeReplacement = () => {
      if (replacement && transport) void closeDiffSession(transport, replacement.session);
      replacement = null;
    };
    const payload = config.payload ?? {};
    const appearance = resolveDiffViewerAppearance(payload.appearance);
    registerDiffViewerThemes(appearance);
    let cancelled = false;
    const streamAbortController = new AbortController();
    const handlePageHide = () => {
      closeReplacement();
      streamAbortController.abort();
      void closeActiveSession();
    };
    window.addEventListener("pagehide", handlePageHide);
    // An empty diff with white space hidden is not "no changes".
    let hidingWhitespace = false;
    // This run's sessionOpen is in flight. Only then does the cleanup close the pending session:
    // the host cancels whatever open is in flight on that close, and after a refresh (which has
    // closed the active session) that would be the next run's open (CancellationError, "Could not
    // render this diff" on Hide imports and Hide white space).
    let opening = false;
    // A reconcile's own generated list, which its stream classifies with before it commits.
    let reconcileGenerated: string[] | null = null;
    const emptyMessage = () =>
      hidingWhitespace
        ? label("noChangesWithWhitespaceHidden")
        : hideImports
          ? label("noChangesWithImportsHidden")
          : typeof payload.emptyMessage === "string"
            ? payload.emptyMessage
            : label("noFileDiffs");
    void (async () => {
      try {
        let patchURL = payload.patchURL as string | undefined;
        // Taken once: a later render of the same source opens its own session.
        const adopted = adoptedSessionRef.current;
        adoptedSessionRef.current = null;
        const session = adopted ? null : diffSessionRequest(payload, transport, sessionSource, hideWhitespace);
        hidingWhitespace = session?.ignoreWhitespace === true;
        if (adopted || session) {
          let opened: SessionOpened;
          if (adopted) {
            opened = adopted.session;
          } else {
            opening = true;
            markDiffOpen("sessionOpen");
            const result = await transport!
              .request({ method: "sessionOpen", params: session! })
              .finally(() => (opening = false));
            if (result.type !== "sessionOpened") {
              throw new DiffTransportError("invalidResponse", "Diff transport did not open a session");
            }
            opened = result.value;
          }
          markDiffOpen("sessionOpened");
          const result = { value: opened };
          const openedSession = {
            sessionId: opened.sessionId,
            capabilityToken: adopted?.capabilityToken ?? String(payload.capabilityToken ?? ""),
          };
          if (cancelled) {
            await closeDiffSession(transport!, openedSession);
            return;
          }
          onResolvedSessionSource(result.value.source);
          // Older sidecars omit the field; the lockfile heuristic still applies.
          const generatedPaths = Array.isArray(result.value.generatedPaths)
            ? result.value.generatedPaths.filter((path): path is string => typeof path === "string")
            : [];
          // Older sidecars omit the field: white space is shown.
          hidingWhitespace = result.value.ignoreWhitespace === true;
          if (reconciling) {
            replacement = {
              session: openedSession,
              patchURL: opened.patch.id,
              generatedPaths,
              whitespaceHidden: hidingWhitespace,
            };
            reconcileGenerated = generatedPaths;
          } else {
            activeSessionRef.current = openedSession;
            dispatch({ type: "set-generated-paths", paths: generatedPaths });
            dispatch({ type: "set-whitespace-hidden", hidden: hidingWhitespace });
          }
          // The host opened it before the page asked: while the page booted ("preopen"), or before
          // anyone clicked, when an agent's turn ended ("warm", with the fingerprint it had then).
          const extra = result.value as { prepared?: unknown; fingerprint?: unknown };
          markDiffAdopted(extra.prepared === "warm" || extra.prepared === "preopen");
          // A reconcile keeps the precomputed fingerprint: until its diff commits, that one is on screen.
          if (!reconciling) {
            hooks?.current.prepared?.(
              extra.prepared === "warm" && typeof extra.fingerprint === "string" ? extra.fingerprint : undefined,
            );
          }
          patchURL = result.value.patch.id;
        }
        if (cancelled || !patchURL) {
          return;
        }
        if (!reconciling) onPatchURL(patchURL);
        // The sidecar's generated list as a set, rebuilt only when the list itself changes.
        let declaredPaths: readonly string[] = [];
        let declaredSet: ReadonlySet<string> = new Set<string>();
        const declaredGenerated = (): ReadonlySet<string> => {
          const paths = reconcileGenerated ?? latestState.current.generatedPaths;
          if (paths !== declaredPaths) {
            declaredPaths = paths;
            declaredSet = new Set(paths);
          }
          return declaredSet;
        };
        const streamedItems: DiffItem[] = [];
        // id -> first index into streamedItems (as findIndex), so a reconcile's rename is O(1), not a scan per rename.
        const streamedIndex = new Map<string, number>();
        // A reconcile's renames, applied to the reader's file and the draft when its items commit.
        const renames: { oldId: string; newId: string }[] = [];
        let heldTree: Parameters<StreamPatchOptions["onTreeSource"]>[0] | null = null;
        if (!reconciling) {
          dispatch({ type: "set-status", status: createDiffViewerStatus(label("parsingDiff"), { loading: true }) });
        }
        await streamPatch({
          getCollapsed: () => latestState.current.options.collapsed,
          initialFileTreeRowCount: getInitialFileTreeRowCount(),
          label,
          signal: streamAbortController.signal,
          onBatch: (items) => {
            if (cancelled) return;
            if (items.length > 0) markDiffOpen("firstBatch");
            for (const item of items) {
              if (!streamedIndex.has(item.id)) streamedIndex.set(item.id, streamedItems.length);
              streamedItems.push(item);
            }
            if (!reconciling) dispatch({ type: "append-items", items });
          },
          onComplete: (metrics) => {
            if (cancelled) return;
            if (reconciling) {
              commitReplacement();
              hooks?.current.beforeReplace?.();
              dispatch({ type: "replace-items", items: streamedItems, renames });
              if (heldTree) dispatch({ type: "set-tree-source", source: heldTree });
            }
            dispatch({ type: "set-metrics", metrics });
            // Every file has arrived, so "Group by kind" can reorder without moving text the
            // reader is already on.
            dispatch({ type: "set-stream-complete" });
            const items = streamedItems;
            if (items.length === 0) {
              dispatch({
                type: "set-status",
                status: createDiffViewerStatus(emptyMessage(), { error: false, loading: false, statusOnly: true }),
              });
              return;
            }
            const lightTheme = appearance.theme?.light;
            const darkTheme = appearance.theme?.dark;
            const themes: string[] = [];
            if (lightTheme) themes.push(lightTheme);
            if (darkTheme && darkTheme !== lightTheme) themes.push(darkTheme);
            const seenLangs = new Set<string>();
            const langs: string[] = [];
            for (let i = 0; i < items.length; i += 1) {
              const diff = items[i]!.fileDiff ?? {};
              const resolved = resolveDiffPreloadLanguages(fileName(diff, ""), diff.lang, diff);
              for (let j = 0; j < resolved.length; j += 1) {
                const lang = resolved[j]!;
                if (!seenLangs.has(lang)) {
                  seenLangs.add(lang);
                  langs.push(lang);
                }
              }
            }
            preloadHighlighter({ themes, langs: langs.length > 0 ? langs : ["text"] }).catch((error) =>
              console.warn("cmux diff highlighter preload failed", error),
            );
          },
          onMetrics: (metrics) => {
            if (!cancelled && !reconciling) dispatch({ type: "set-metrics", metrics });
          },
          onRename: (rename) => {
            if (cancelled) return;
            if (!reconciling) {
              dispatch({ type: "rename-item", oldId: rename.oldId, newId: rename.newId });
              return;
            }
            renames.push({ oldId: rename.oldId, newId: rename.newId });
            const index = streamedIndex.get(rename.oldId);
            if (index != null && streamedItems[index]?.id === rename.oldId) {
              streamedItems[index] = { ...streamedItems[index], id: rename.newId };
              streamedIndex.delete(rename.oldId);
              if (!streamedIndex.has(rename.newId)) streamedIndex.set(rename.newId, index);
            }
          },
          onTreeSource: (source) => {
            if (cancelled) return;
            if (reconciling) heldTree = source;
            else dispatch({ type: "set-tree-source", source });
          },
          isGeneratedPath: (path) => isGeneratedDiffPath(path, declaredGenerated()),
          ...(hideImports ? { filterFileText: withoutImportOnlyHunks } : {}),
          parsePatchFiles,
          patchURL,
          processFile,
        });
      } catch (error) {
        if (cancelled) {
          return;
        }
        const empty = error instanceof DiffTransportError && error.code === "emptyDiff";
        if (reconciling && empty) {
          commitReplacement();
          dispatch({ type: "replace-items", items: [] });
        } else if (reconciling) {
          // The diff on screen stays with its own session; the freshness check marks it stale.
          console.warn("cmux diff viewer reconcile failed", String((error as any)?.message ?? error));
          closeReplacement();
          if (retained) retained.current = null;
          dispatch({ type: "end-reconcile" });
          return;
        }
        if (!empty) {
          // Error objects JSON.stringify to {} in the native console mirror,
          // so serialize the message and stack explicitly.
          console.error(
            "cmux diff viewer render failed",
            String((error as any)?.stack ?? (error as any)?.message ?? error),
          );
        }
        // A repository on another machine that cannot answer (offline, too old): the host's
        // localized reason, not a generic failure.
        const machine =
          error instanceof DiffTransportError && error.code.startsWith(MACHINE_ERROR_PREFIX)
            ? error.message
            : undefined;
        dispatch({
          type: "set-status",
          status: createDiffViewerStatus(empty ? emptyMessage() : (machine ?? label("renderFailed")), {
            error: !empty,
            loading: false,
            statusOnly: true,
          }),
        });
      }
    })();
    return () => {
      cancelled = true;
      streamAbortController.abort();
      window.removeEventListener("pagehide", handlePageHide);
      // The session a reconcile keeps on screen stays open for it; a replacement not yet committed closes.
      closeReplacement();
      const kept = retained?.current != null && activeSessionRef.current === retained.current;
      if (opening || (activeSessionRef.current && !kept)) void closeActiveSession();
    };
  }, [
    activeSessionRef,
    closeActiveSession,
    config,
    dispatch,
    label,
    latestState,
    onPatchURL,
    onResolvedSessionSource,
    renderGeneration,
    sessionSource,
    transport,
    adoptedSessionRef,
    hideWhitespace,
    hideImports,
    hooks,
  ]);
}

export function usePendingReplacement(
  payload: any,
  label: DiffViewerLabelResolver,
  dispatch: React.Dispatch<AppAction>,
  transport: DiffTransport | null,
) {
  const started = useRef(false);
  useEffect(() => {
    if (started.current) {
      return;
    }
    started.current = true;
    if (payload.pendingReplacement === true) {
      dispatch({
        type: "set-status",
        status: createDiffViewerStatus(payload.statusMessage ?? label("loadingDiff"), { loading: true, pending: true }),
      });
      if (diffSessionRequest(payload, transport)) {
        return;
      }
      // The native host replaces the file and navigates this surface when Git
      // generation completes. Custom-scheme resources never use an HTTP wait
      // endpoint, so keep the loading state until that navigation arrives.
      if (window.location.protocol === "cmux-diff-viewer:") {
        return;
      }
      fetch("/__cmux_diff_viewer_wait" + window.location.pathname, { cache: "no-store" })
        .then(async (response) => {
          if (!response.ok) {
            throw new Error("replacement failed");
          }
          const text = await response.text();
          if (!text.includes('data-cmux-diff-pending="true"')) {
            window.location.reload();
          }
        })
        .catch((error) => {
          document.documentElement.dataset.cmuxDiffWait = "failed";
          dispatch({
            type: "set-status",
            status: createDiffViewerStatus(label("renderFailed"), { error: true, loading: false, statusOnly: true }),
          });
          console.warn("cmux diff viewer deferred load failed", error);
        });
      return;
    }
    if (typeof payload.statusMessage === "string" && payload.statusMessage.length > 0) {
      dispatch({
        type: "set-status",
        status: createDiffViewerStatus(payload.statusMessage, {
          error: payload.statusIsError === true,
          loading: false,
          statusOnly: true,
        }),
      });
    }
  }, [dispatch, label, payload, transport]);
}

/**
 * Parses a deferred file (deferred-parse.ts) once it is expanded, by Load
 * diff, its header bar, the files tree or find. The parse runs in a task
 * after the expanding commit, so the click's own frame stays short, and its
 * result replaces the placeholder in place.
 */
export function useDeferredHydration(items: DiffItem[], dispatch: React.Dispatch<AppAction>) {
  type PendingHydration = { item: DiffItem; timer?: ReturnType<typeof setTimeout> };
  const pending = useRef(new Map<string, PendingHydration>());
  useEffect(() => {
    const scheduled = pending.current;
    for (const item of items) {
      if (item.collapsed || item.fileDiff?.[DEFERRED_PATCH_KEY] == null || scheduled.has(item.id)) {
        continue;
      }
      const entry: PendingHydration = { item };
      scheduled.set(item.id, entry);
      entry.timer = setTimeout(() => {
        if (scheduled.get(item.id) !== entry) return;
        scheduled.delete(item.id);
        const fileDiff = hydrateDeferredFileDiff(item.fileDiff, processFile);
        if (fileDiff != null) {
          resolveDiffItemLanguage({ ...item, fileDiff } as DiffItem);
          // Carry the placeholder identity through the reducer as a second line of defense. React
          // may defer passive effect cleanup until after a zero-delay task, and path-derived ids can
          // be reused by the replacement session in that window.
          dispatch({ type: "hydrate-item", itemId: item.id, fileDiff, expectedFileDiff: item.fileDiff });
        }
      }, 0);
    }
    return () => {
      for (const entry of scheduled.values()) if (entry.timer !== undefined) clearTimeout(entry.timer);
      scheduled.clear();
    };
  }, [dispatch, items]);
}

export function useDiffTransport(config: DiffTransportConfig | undefined): DiffTransport | null {
  const transportRef = useRef<DiffTransport | null | undefined>(undefined);
  if (transportRef.current === undefined) {
    transportRef.current = createDiffTransport(config);
  }
  useEffect(() => {
    const transport = transportRef.current;
    return () => transport?.close();
  }, []);
  return transportRef.current;
}
