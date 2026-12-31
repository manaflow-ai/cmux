// The gallery shell: the entry list, the controls and the stages. Its whole state is the route
// (router.tsx: `#/<entry>/<variant>?<controls>`), so a link reproduces a view and Back and
// Forward walk the views. Each stage is an iframe of frame.html with the same controls, so a
// stage is isolated (its own document, globals, stylesheets and language) and is exactly what
// the matrix runner screenshots. The shell's own colors are the current theme's tokens.
import { startVisibleInterval } from "../../ui/visibleInterval";
import { useRouterState } from "@tanstack/react-router";
import { useMemo, useState, useSyncExternalStore, type ReactNode } from "react";
import { readyEntries, type EntryState } from "../entryStore";
import { LOCALES, PSEUDO_LOCALES, type GalleryEnv } from "../env";
import type { GalleryEntry } from "../format";
import { choiceLabel } from "../options";
import { ageText, liveStatus, type LiveStatus } from "../liveStatus";
import { getEntryStore } from "../registry";
import { DEFAULT_DARK_THEME, themeIsDark } from "../theme/ghostty";
import { css } from "../theme/tokens";
import { themeTokens } from "../theme/web";
import themes from "virtual:cmux-gallery/themes";
import { EntryBoundary } from "./EntryBoundary";
import { createGalleryRouter, validateShellSearch, VIEWS, type ShellSearch, type View } from "./router";
import { GalleryVariantPick } from "./GalleryVariantPick";
import { CompareView } from "./CompareView";
import { BrowseView } from "./BrowseView";
import { Controls, SAMPLE_THEMES, Stage, useRoom } from "./Stage";
import { Tunables } from "./Tunables";
import { EntryOptions } from "./EntryOptions";
import { EXPERIMENTAL_AREA, sidebarGroups } from "./groups";
import { experimentalLabel } from "./strings";
import { UiProvider, languageDirection } from "../../ui/UiProvider";
import { Toolbar, ToolbarToggleGroup } from "../../ui/Toolbar";

const VIEW_LABELS: Record<View, string> = {
  variant: "Variant",
  variants: "All variants",
  locales: "All locales",
  themes: "Themes",
  compare: "Compare arms",
  browse: "Browse gallery",
};

const FULL_SHA_RE = /^[0-9a-f]{40}$/;
const FILTER_WORD_SPLIT_RE = /\s+/;
const VIEW_SET: ReadonlySet<string> = new Set(VIEWS);
const ALL_VIEW_OPTIONS = VIEWS.map((view) => ({ value: view, label: VIEW_LABELS[view] }));
const NON_COMPARE_VIEW_OPTIONS = VIEWS.filter((view) => view !== "compare").map((view) => ({
  value: view,
  label: VIEW_LABELS[view],
}));
const ALL_LOCALES = [...LOCALES, ...PSEUDO_LOCALES];

let cachedShellThemesByName: Map<string, (typeof themes)[number]> | undefined;

function getShellThemesByName(): Map<string, (typeof themes)[number]> {
  if (!cachedShellThemesByName) {
    cachedShellThemesByName = new Map();
    for (let i = 0; i < themes.length; i += 1) {
      const candidate = themes[i]!;
      if (!cachedShellThemesByName.has(candidate.name)) cachedShellThemesByName.set(candidate.name, candidate);
    }
  }
  return cachedShellThemesByName;
}

function firstVariantKey(variants: Record<string, unknown>): string | undefined {
  for (const key in variants) {
    if (Object.hasOwn(variants, key)) return key;
  }
  return undefined;
}

function variantCountOf(variants: Record<string, unknown>): number {
  let count = 0;
  for (const key in variants) {
    if (Object.hasOwn(variants, key)) count += 1;
  }
  return count;
}

export const { router } = createGalleryRouter(Layout);

type Address = { entry: string; variant: string; search: ShellSearch; sourcePath?: string };

function href({ entry, variant, search }: Address): string {
  const location = router.buildLocation({
    to: `/${encodeURIComponent(entry)}/${encodeURIComponent(variant)}`,
    search,
  } as never);
  return router.history.createHref(location.href);
}

function go({ entry, variant, search }: Address, replace = false): void {
  void router.navigate({
    to: `/${encodeURIComponent(entry)}/${encodeURIComponent(variant)}`,
    search,
    replace,
  } as never);
}

/** The team review feed. Private: VITE_CMUX_TEAM_FEED_URL names it; unset, the link is hidden. */
const TEAM_FEED_URL: string | undefined = import.meta.env?.VITE_CMUX_TEAM_FEED_URL || undefined;

/** Small, durable handoff actions: copy the exact shell route and jump to the shared review feed. */
function GalleryLinks({ address }: { address: Address }) {
  const [copied, setCopied] = useState(false);
  const permalink = href(address);
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(new URL(permalink, window.location.href).href);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 1600);
    } catch {
      // Clipboard access is optional in locked-down previews; the permalink remains usable.
    }
  };
  return (
    <div className="gallery-header-links" aria-label="Gallery links">
      <a href="app.html" title="One whole cmux window around the live agent pane">
        Whole app
      </a>
      <a href={permalink} title="Open this exact gallery state">
        Permalink
      </a>
      <button type="button" onClick={copy} aria-live="polite">
        {copied ? "Copied" : "Copy link"}
      </button>
      {TEAM_FEED_URL && (
        <a href={TEAM_FEED_URL} target="_blank" rel="noreferrer">
          Team feed
        </a>
      )}
    </div>
  );
}

/** Every entry file's load, re-rendered when one changes (entryStore.ts). */
function useEntryStates(): readonly EntryState[] {
  const store = getEntryStore();
  return useSyncExternalStore(store.subscribe, store.getSnapshot);
}

/** The entry a state stands for: the loaded one, else the last one that file loaded. */
const known = (state: EntryState): GalleryEntry | undefined => state.entry ?? state.lastGood;

/**
 * The current address: the route's params and validated search, and the entry file it names. A
 * broken file keeps its address (its last good id), so its error card shows where the entry was.
 */
function useAddress(states: readonly EntryState[]): Address & { state: EntryState | undefined } {
  const location = useRouterState({ router: router as never, select: (state) => state.location });
  return useMemo(() => {
    const [, entryId = "", variantId = ""] = location.pathname.split("/").map(decodeURIComponent);
    const named = states.find((state) => known(state)?.id === entryId);
    let fallback: EntryState | undefined;
    if (!named) {
      const grouped = sidebarGroups(states);
      outer: for (let g = 0; g < grouped.length; g += 1) {
        const groupStates = grouped[g]!.states;
        for (let i = 0; i < groupStates.length; i += 1) {
          const candidate = groupStates[i]!;
          if (candidate.status === "ready" && candidate.entry) {
            fallback = candidate;
            break outer;
          }
        }
      }
    }
    const state = named ?? fallback;
    const entry = state && known(state);
    const variant =
      entry && Object.hasOwn(entry.variants, variantId)
        ? variantId
        : ((entry ? firstVariantKey(entry.variants) : undefined) ?? variantId);
    const search = validateShellSearch(location.search as Record<string, unknown>);
    return { entry: entry?.id ?? entryId, variant, search, state, sourcePath: state?.path };
  }, [location, states]);
}

/** Text with the filter's match marked. */
function Highlight({ text, needle }: { text: string; needle: string }): ReactNode {
  const at = needle ? text.toLowerCase().indexOf(needle) : -1;
  if (at < 0) return text;
  return (
    <>
      {text.slice(0, at)}
      <mark>{text.slice(at, at + needle.length)}</mark>
      {text.slice(at + needle.length)}
    </>
  );
}

/** Scrolls the current (or keyboard-active) chip into view when it mounts or becomes current. */
const reveal = (node: HTMLElement | null) => node?.scrollIntoView({ block: "nearest" });

function Sidebar({ address, states, status }: { address: Address; states: readonly EntryState[]; status: LiveStatus }) {
  const [filter, setFilter] = useState("");
  const [active, setActive] = useState(-1);
  const [browseAll, setBrowseAll] = useState(false);
  const needle = filter.trim().toLowerCase();
  const words = needle ? needle.split(FILTER_WORD_SPLIT_RE) : [];
  const entries = readyEntries(states);
  const groups = sidebarGroups(states);
  const experimental = experimentalLabel(address.search.locale);
  const focusedEntry = entries.find((entry) => entry.id === address.entry);
  const focused = !needle && !browseAll;
  // Every word of the filter must appear somewhere in the entry's text or the variant's: "columns
  // iphone" finds the iPhone variant of the columns sidebar. Options' labels and choices count too.
  const computeVariantsOf = (entry: GalleryEntry): string[] => {
    if (words.length === 0) return Object.keys(entry.variants);
    const parts: string[] = [entry.area, entry.title, entry.id];
    if (entry.experimental) parts.push(experimental);
    if (entry.keywords) {
      for (let i = 0; i < entry.keywords.length; i += 1) parts.push(entry.keywords[i]!);
    }
    if (entry.options) {
      for (let i = 0; i < entry.options.length; i += 1) {
        const option = entry.options[i]!;
        parts.push(option.label);
        if (option.kind === "choice") {
          for (let c = 0; c < option.choices.length; c += 1) parts.push(choiceLabel(option.choices[c]!));
        }
      }
    }
    const text = parts.join(" ").toLowerCase();
    const matched: string[] = [];
    for (const variant in entry.variants) {
      if (!Object.hasOwn(entry.variants, variant)) continue;
      const haystack = `${text} ${variant} ${entry.variants[variant]?.note ?? ""}`.toLowerCase();
      let allMatch = true;
      for (let w = 0; w < words.length; w += 1) {
        if (!haystack.includes(words[w]!)) {
          allMatch = false;
          break;
        }
      }
      if (allMatch) matched.push(variant);
    }
    return matched;
  };
  // The filter's arrow keys walk every visible variant in order; Return opens the active one.
  const visibleGroups = focused
    ? groups.filter((group) => group.states.some((state) => known(state)?.id === address.entry))
    : groups;
  const matchedByEntry = new Map<GalleryEntry, string[]>();
  const flat: Array<{ entry: string; variant: string }> = [];
  const flatIndex = new Map<string, number>();
  for (let g = 0; g < visibleGroups.length; g += 1) {
    const groupStates = visibleGroups[g]!.states;
    for (let s = 0; s < groupStates.length; s += 1) {
      const state = groupStates[s]!;
      if (state.status !== "ready" || !state.entry) continue;
      const matched = computeVariantsOf(state.entry);
      matchedByEntry.set(state.entry, matched);
      for (let v = 0; v < matched.length; v += 1) {
        const variant = matched[v]!;
        const key = `${state.entry.id} ${variant}`;
        if (!flatIndex.has(key)) flatIndex.set(key, flat.length);
        flat.push({ entry: state.entry.id, variant });
      }
    }
  }
  const variantsOf = (entry: GalleryEntry) => matchedByEntry.get(entry) ?? computeVariantsOf(entry);
  let total = 0;
  for (let i = 0; i < entries.length; i += 1) total += variantCountOf(entries[i]!.variants);
  /** Options belong to the stage they were set on: opening another variant or entry drops them, so
   *  every variant link opens the variant's own named state. */
  const searchFor = (entryId: string, variantName: string) =>
    entryId === address.entry && variantName === address.variant ? address.search : { ...address.search, opts: "" };
  const open = (target: { entry: string; variant: string }) =>
    go({ ...target, search: searchFor(target.entry, target.variant) });
  const browseSearch = { ...address.search, view: "browse" as const };
  return (
    <nav className="gallery-list" aria-label="Gallery entries">
      <div className="gallery-filter">
        <Revision status={status} />
        <input
          type="search"
          placeholder={`Filter ${entries.length} entries, ${total} variants`}
          value={filter}
          aria-label="Filter entries and variants"
          onChange={(event) => {
            const value = event.target.value;
            setFilter(value);
            if (value.trim()) setBrowseAll(true);
            setActive(-1);
          }}
          // ui-allow: the gallery's own filter field moves through its result list (a dev tool).
          onKeyDown={(event) => {
            if (event.key === "ArrowDown" || event.key === "ArrowUp") {
              event.preventDefault();
              const step = event.key === "ArrowDown" ? 1 : -1;
              setActive((current) => Math.max(0, Math.min(flat.length - 1, current + step)));
            } else if (event.key === "Enter" && flat.length) {
              open(flat[Math.max(0, active)]!);
            }
          }}
        />
        {focusedEntry && (
          <div className="gallery-focus-card" aria-live="polite">
            <span className="gallery-focus-label">Focused</span>
            <strong>{focusedEntry.title}</strong>
            <button type="button" className="gallery-focus-toggle" onClick={() => setBrowseAll((value) => !value)}>
              {browseAll ? "Focus current" : "Browse all"}
            </button>
          </div>
        )}
        <a
          className="gallery-browse-link"
          href={href({ ...address, search: browseSearch })}
          aria-current={address.search.view === "browse" ? "page" : undefined}
          onClick={(event) => {
            event.preventDefault();
            go({ ...address, search: browseSearch });
          }}
        >
          Browse gallery
        </a>
      </div>
      {visibleGroups.map(({ area, states: all }) => {
        const scoped = focused ? all.filter((state) => known(state)?.id === address.entry) : all;
        // A broken or loading file always shows (its card names the file); a loaded one when it matches.
        const items = scoped.filter((state) => state.status !== "ready" || variantsOf(state.entry!).length > 0);
        if (needle && items.length === 0) return null;
        let variantCount = 0;
        for (let i = 0; i < scoped.length; i += 1) {
          const loadedEntry = scoped[i]!.entry;
          if (loadedEntry) variantCount += variantCountOf(loadedEntry.variants);
        }
        return (
          <section key={area} className="gallery-group">
            <h2>
              {area === EXPERIMENTAL_AREA ? experimental : area}{" "}
              <span className="gallery-count">
                {all.length} · {variantCount}
              </span>
            </h2>
            {all.length === 0 && <p className="gallery-none">No entries yet</p>}
            {items.map((state) => (
              <EntryBoundary
                key={state.path}
                state={state}
                compact
                loading={<div className="gallery-entry gallery-entry-loading">{known(state)?.title ?? state.path}</div>}
                render={(entry) => (
                  <div className="gallery-entry">
                    <div className="gallery-entry-title">
                      <Highlight text={entry.title} needle={words[0] ?? ""} />
                      <span className="gallery-entry-id">{entry.id}</span>
                    </div>
                    <ul className="gallery-variants">
                      {variantsOf(entry).map((variant) => {
                        const current = entry.id === address.entry && variant === address.variant;
                        const index = flatIndex.get(`${entry.id} ${variant}`) ?? -1;
                        return (
                          <li key={variant}>
                            <a
                              ref={current || index === active ? reveal : undefined}
                              href={href({ entry: entry.id, variant, search: searchFor(entry.id, variant) })}
                              aria-current={current ? "page" : undefined}
                              data-active={index === active ? "" : undefined}
                              onClick={(event) => {
                                event.preventDefault();
                                open({ entry: entry.id, variant });
                              }}
                            >
                              <Highlight text={variant} needle={words[words.length - 1] ?? ""} />
                            </a>
                          </li>
                        );
                      })}
                    </ul>
                  </div>
                )}
              />
            ))}
          </section>
        );
      })}
    </nav>
  );
}

/** The commit the gallery serves and its age; `live` on the live dev server, `build` on a static one. */
function Revision({ status }: { status: LiveStatus }) {
  const now = useMinuteClock();
  const short = status.sha.slice(0, 12);
  const url = FULL_SHA_RE.test(status.sha) ? `https://github.com/manaflow-ai/cmux/commit/${status.sha}` : undefined;
  return (
    <div className="gallery-revision" title={`${status.branch ? `${status.branch}: ` : ""}${status.subject}`}>
      <span className={status.live ? "gallery-revision-live" : undefined}>{status.live ? "live" : "build"}</span>{" "}
      {url ? (
        <a href={url} target="_blank" rel="noreferrer">
          <code>{short}</code>
        </a>
      ) : (
        <code>{short}</code>
      )}{" "}
      · {status.committedAt ? `${ageText(status.committedAt, now)} old` : "age unknown"}
    </div>
  );
}

/** Compile errors outside the shell (live server) and entry files that failed to load. */
function ErrorBanner({ states, status }: { states: readonly EntryState[]; status: LiveStatus }) {
  const failed: string[] = [];
  let failedSet: Set<string> | undefined;
  for (let i = 0; i < states.length; i += 1) {
    const state = states[i]!;
    if (state.status === "error") {
      failed.push(state.path);
      if (!failedSet) failedSet = new Set();
      failedSet.add(state.path);
    }
  }
  const compile = status.errors.filter((error) => {
    if (error.kind === "stage" || !failedSet) return true;
    for (let i = 0; i < error.entries.length; i += 1) {
      if (failedSet.has(error.entries[i]!)) return false;
    }
    return true;
  });
  if (failed.length === 0 && compile.length === 0) return null;
  return (
    <div className="gallery-banner" role="alert" data-gallery-banner="">
      <strong>
        {failed.length > 0 && `${failed.length} ${failed.length === 1 ? "entry does" : "entries do"} not load`}
        {failed.length > 0 && compile.length > 0 && " · "}
        {compile.length > 0 && `compile error in ${compile.length} ${compile.length === 1 ? "file" : "files"}`}
      </strong>
      : {[...failed, ...compile.map((error) => error.file)].join(", ")}. The other entries keep working.
    </div>
  );
}

/** Date.now(), re-read once a minute (the revision's age). */
let minuteNow = Date.now();
const minuteListeners = new Set<() => void>();
let stopMinuteTimer: (() => void) | undefined;
function subscribeMinute(listener: () => void): () => void {
  minuteListeners.add(listener);
  stopMinuteTimer ??= startVisibleInterval(() => {
    minuteNow = Date.now();
    for (const each of minuteListeners) each();
  }, 30_000);
  return () => {
    minuteListeners.delete(listener);
    if (minuteListeners.size === 0 && stopMinuteTimer !== undefined) {
      stopMinuteTimer();
      stopMinuteTimer = undefined;
    }
  };
}
const useMinuteClock = () => useSyncExternalStore(subscribeMinute, () => minuteNow);

/** The shell's chrome colors from the current theme (the gallery's own token pipeline). */
function shellColors(search: ShellSearch): Record<string, string> {
  const byName = getShellThemesByName();
  const theme = byName.get(search.theme) ?? byName.get(DEFAULT_DARK_THEME);
  if (!theme) return {};
  const tokens = themeTokens(theme);
  return {
    "--cmux-text": css(tokens.textPrimary),
    "--cmux-text-secondary": css(tokens.textSecondary),
    "--cmux-background": css(tokens.chromeBackground),
    "--cmux-separator": css(tokens.separator),
    "--cmux-hover": css(tokens.hoverFill),
    "--g-bg": css({ ...tokens.windowBackground, alpha: 1 }),
    "--g-panel": css(tokens.chromeBackground),
    "--g-text": css(tokens.textPrimary),
    "--g-muted": css(tokens.textSecondary),
    "--g-line": css(tokens.separator),
    "--g-current": css(tokens.selectionFill),
    "--g-hover": css(tokens.hoverFill),
    "--g-mark": css({ ...tokens.attention, alpha: 0.35 }),
    colorScheme: themeIsDark(theme) ? "dark" : "light",
  };
}

function Layout() {
  const states = useEntryStates();
  const status = useSyncExternalStore(liveStatus.subscribe, liveStatus.get);
  const address = useAddress(states);
  const { state, search } = address;
  const [container, setContainer] = useState<HTMLDivElement | null>(null);
  return (
    <div ref={setContainer} className="gallery" style={shellColors(search)}>
      <UiProvider container={container} dir={languageDirection(search.locale)}>
        <Sidebar address={address} states={states} status={status} />
        <main className="gallery-main">
          <ErrorBanner states={states} status={status} />
          {search.view === "browse" ? (
            <BrowseEntryView address={address} states={states} />
          ) : state ? (
            <EntryBoundary
              key={state.path}
              state={state}
              loading={<p className="gallery-empty">Loading {state.path}</p>}
              render={(entry) => <EntryView entry={entry} address={address} status={status} />}
            />
          ) : states.length === 0 ? (
            <p className="gallery-empty">No gallery entries. Add a *.gallery.ts file.</p>
          ) : states.every((each) => each.status === "error") ? (
            <p className="gallery-empty">No entry loads. Each file's error is in the list.</p>
          ) : (
            <p className="gallery-empty">Loading</p>
          )}
        </main>
      </UiProvider>
    </div>
  );
}

/** Browse is registry-wide, so it must not wait for the route's current entry to load. */
function BrowseEntryView({ address, states }: { address: Address; states: readonly EntryState[] }) {
  const { search } = address;
  const current = states.find((state) => known(state)?.id === address.entry);
  const canCompare = Boolean(current && known(current)?.experiment);
  const env: GalleryEnv = search;
  const pathByEntryId = new Map<string, string>();
  for (let i = 0; i < states.length; i += 1) {
    const state = states[i]!;
    const id = state.entry?.id;
    if (id !== undefined && !pathByEntryId.has(id)) pathByEntryId.set(id, state.path);
  }
  return (
    <>
      <header className="gallery-header">
        <fieldset className="gallery-segmented">
          <legend>View</legend>
          {VIEWS.filter((view) => view !== "compare" || canCompare).map((view) => (
            <label key={view}>
              <input
                type="radio"
                name="view"
                aria-label={VIEW_LABELS[view]}
                checked={search.view === view}
                onChange={() => go({ ...address, search: { ...search, view } })}
              />
              {VIEW_LABELS[view]}
            </label>
          ))}
        </fieldset>
        <Controls
          env={env}
          onChange={(next) =>
            go(
              {
                ...address,
                search: {
                  ...next,
                  view: search.view,
                  compare: search.compare,
                  tune: search.tune,
                  opts: search.opts,
                  browse: search.browse,
                },
              },
              true,
            )
          }
        />
        <GalleryLinks address={address} />
      </header>
      <BrowseView
        entries={readyEntries(states)}
        env={env}
        tune={search.tune}
        browse={search.browse}
        onBrowseChange={(browse, replace = true) => go({ ...address, search: { ...search, browse } }, replace)}
        onOpen={(target, targetVariant) =>
          go({ entry: target.id, variant: targetVariant, search: { ...search, view: "variant", opts: "" } })
        }
        hrefFor={(target, targetVariant) =>
          href({ entry: target.id, variant: targetVariant, search: { ...search, view: "variant", opts: "" } })
        }
        sourceFor={(target) => pathByEntryId.get(target.id)}
      />
    </>
  );
}

/** One entry's header and stages. */
function EntryView({ entry, address, status }: { entry: GalleryEntry; address: Address; status: LiveStatus }) {
  const [stagesRef, room] = useRoom();
  const { search } = address;
  const variant = entry.variants[address.variant] ? address.variant : firstVariantKey(entry.variants)!;
  const env: GalleryEnv = search;
  let stages: { key: string; variant: string; env: GalleryEnv; label?: string }[];
  switch (search.view) {
    case "variants":
      stages = Object.keys(entry.variants).map((name) => ({ key: name, variant: name, env }));
      break;
    case "locales":
      stages = ALL_LOCALES.map((locale) => ({
        key: locale,
        variant,
        env: { ...env, locale },
        label: `${variant} · ${locale}`,
      }));
      break;
    case "themes": {
      const byName = getShellThemesByName();
      stages = [];
      for (let i = 0; i < SAMPLE_THEMES.length; i += 1) {
        const name = SAMPLE_THEMES[i]!;
        if (!byName.has(name)) continue;
        stages.push({
          key: name,
          variant,
          env: { ...env, theme: name, colorScheme: "auto" as const },
          label: `${variant} · ${name}`,
        });
      }
      break;
    }
    default:
      stages = [{ key: variant, variant, env }];
  }
  return (
    <>
      <header className="gallery-header">
        <h1>
          {entry.title} <small>{entry.id}</small> <small>· {variant}</small>
          {entry.experimental && <span className="gallery-experimental">{experimentalLabel(env.locale)}</span>}
        </h1>
        <Toolbar label="Gallery controls" className="gallery-toolbar">
          <ToolbarToggleGroup
            label="View"
            value={search.view}
            options={entry.experiment ? ALL_VIEW_OPTIONS : NON_COMPARE_VIEW_OPTIONS}
            onValueChange={(value) => {
              if (VIEW_SET.has(value)) go({ ...address, search: { ...search, view: value as View } });
            }}
          />
          <Controls
            env={env}
            onChange={(next) =>
              go(
                {
                  ...address,
                  search: {
                    ...next,
                    view: search.view,
                    compare: search.compare,
                    tune: search.tune,
                    opts: search.opts,
                    browse: search.browse,
                  },
                },
                true,
              )
            }
          />
        </Toolbar>
        <GalleryLinks address={address} />
        {entry.options && entry.options.length > 0 && entry.host === "component" && (
          <EntryOptions
            options={entry.options}
            opts={search.opts}
            props={(entry.variants[variant]?.props ?? {}) as Record<string, unknown>}
            onChange={(opts) => go({ ...address, search: { ...search, opts } }, true)}
          />
        )}
        {entry.tunables && entry.tunables.length > 0 && (
          <Tunables
            tunables={entry.tunables}
            tune={search.tune}
            onChange={(tune) => go({ ...address, search: { ...search, tune } }, true)}
          />
        )}
        <details className="gallery-covers">
          <summary>
            {entry.host} · covers {entry.covers.length}
          </summary>
          {entry.covers.join(", ")}
        </details>
      </header>
      <div ref={stagesRef} className={`gallery-stages gallery-stages--${search.view}`}>
        {entry.experiment && search.view === "compare" ? (
          <CompareView
            entry={entry}
            experiment={entry.experiment}
            variant={variant}
            env={env}
            tune={search.tune}
            opts={search.opts}
            sourcePath={address.sourcePath}
            revisionSha={status.sha}
            compare={search.compare}
            room={room}
            onCompare={(compare, replace) => go({ ...address, search: { ...search, compare } }, replace)}
          />
        ) : entry.pick && search.view === "variants" ? (
          <GalleryVariantPick
            entry={entry}
            locale={env.locale}
            preview={(name) => (
              <Stage
                entry={entry}
                state={name}
                env={env}
                tune={search.tune}
                opts={search.opts}
                sourcePath={address.sourcePath}
                available={{ width: 420, height: room.height }}
                thumbnail
              />
            )}
          />
        ) : (
          stages.map((stage) => (
            <Stage
              key={search.view === "variant" ? "stage" : stage.key}
              entry={entry}
              state={stage.variant}
              env={stage.env}
              tune={search.tune}
              opts={search.opts}
              sourcePath={address.sourcePath}
              label={stage.label}
              available={{
                width: Math.max(320, room.width - 4),
                height: Math.max(240, room.height),
              }}
              thumbnail={search.view !== "variant"}
            />
          ))
        )}
      </div>
    </>
  );
}
