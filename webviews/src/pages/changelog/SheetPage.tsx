// The What's New sheet, the page's default design (Lawrence 2026-10-31, msg 19251: "what's new page
// looks bad, make many variations for me to pick from"; the default of cmux-shots/whatsnew-variations).
// Laid out as the What's New sheet of an Apple app: "What's New", then the release days newest first,
// each under its date. A day's changes sit under the app area each is in (Sidebar, Agent chat,
// Terminal, Cloud, …, then Other), each area a glyph, its name and its count, the most changed area
// first, the area list of #22838 (Leo 2026-11-02: "why is the what's new the 0 information density
// one", on a day that listed every change as one long run of the same arrow). Each change is one
// tight line: its title, then what its description adds; a long area shows its first rows and
// "Show more". A long index draws only the days on screen and a few either side (JournalPage
// useDayWindow); a day redraws only when its own notes or builds change. No internal codes, filler or infrastructure (model.ts readableItem, readableChange.ts WORK_CODES,
// readableChange). No version tags, build numbers or pull request chips: the Ledger
// (`design=ledger`) keeps them. A day with nothing a person would notice says "Maintenance and
// fixes". Days load as they near the viewport (JournalPage.loadNear); J and K move between them.
// `layout` (the route's `sheet=`) sets the rows; styles.css .cls-inline. A row's kind (model.ts
// rowKind reads a machine line's wording) marks it in the gutter under the area glyph: a plus for
// New, a check for Fixed, a shield for Security, nothing for Improved, so a day is not one run of
// the same mark (Leo 2026-11-02). Model.ts readableItem joins a line that is the rest of its title
// back into the title, and a line that repeats it becomes the title.
// A row from a public manaflow-ai/cmux pull request opens it (Leo 2026-11-07: "this could maybe
// still be better with linking to prs... or not necessarily actually since we have some in
// private? hm."): its title is the link, and its `#N` shows quietly at the row's end (`links`, the
// route's `prs=`). A change from a private repository has no link, name or number
// (ChangePullRequest publicPullNumber). Rows wrap to show their whole line, never cut with "…"
// (Leo 2026-11-07: "i just still think it might be a bit too narrow in the full screen").
// Each day's header has "Versions" (Leo 2026-11-05: "Like literally with a click to a past nightly
// ... through the What's New page, you can just get back to a prior version if you wanted to"): its
// builds, each with its commit, its changes since the build before, and Install, which asks once,
// then has the app download that build, check its signature and team, and restart into it.
// A click on a row of the sidebar Updated card's list opens this page at that change (Leo
// 2026-11-08: "maybe just bring them to the section in what's new aka bringing that tab up"):
// `focus` (the route's `entry=` and `area=`) scrolls to the row with that title, else to the area's
// section, unfolds the area that hides it, and marks it for a moment (useFocusScroll).
// A curated change whose highlight carries a before/after pair shows it under its line
// (MediaCompare.tsx); the sheet shows no other pictures.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { prefersReducedMotion } from "../../ui/mediaQuery";
import { Fragment, memo, useEffect, useMemo, useRef, useState, type CSSProperties, type ReactNode } from "react";
import { KeyboardScope } from "../../ui/KeyboardScope";
import { Button } from "../../ui/Button";
import { Icon } from "../settings/icons";
import type { Strings } from "../shared/i18n";
import { areaOf, byArea, type AreaKey } from "./areas";
import {
  dayLabel,
  groupByDay,
  isFiller,
  mergedView,
  rowKind,
  titleKey,
  type MediaRef,
  type ReleaseView,
} from "./model";
import { withoutWorkCodes } from "./readableChange";
import { dayGap } from "./JournalPage";
import { dayKey, dayRef, journalKeys, loadNear, sameDay, useDayWindow } from "./journalDays";
import { Maintenance, Media } from "./ReleaseParts";
import { publicPullNumber, pullURL } from "./ChangePullRequest";
import type { ChangelogFocus, ChangelogSnapshot, ChangelogStore } from "./store";
import type { IndexEntry, ReleaseNotes, SheetLayout, SheetLinks, WhatsNewCategory } from "./types";

export function SheetPage({
  store,
  strings,
  s,
  layout = "inline",
  links = "hover",
  focus,
}: {
  store: ChangelogStore;
  strings: Strings;
  s: ChangelogSnapshot;
  layout?: SheetLayout;
  links?: SheetLinks;
  /** The change to bring into view (the route's `entry=` and `area=`). */
  focus?: ChangelogFocus;
}) {
  const entry = focus?.entry ? titleKey(focus.entry) : undefined;
  const days = useMemo(() => groupByDay(s.builds), [s.builds]);
  // The day holding the focused change, however far down the index (useFocusDay).
  const found = useFocusDay(entry, focus?.n, days, s.inSpan, store, strings.language);
  // While a focus may ask for a row, the days it can be in stay drawn, so useFocusScroll finds it:
  // the focused change's own day once it is known, else the update's days (or the newest).
  const pinned = useMemo(
    () => (!focus ? [] : found !== undefined && found >= 0 ? [found] : focusDays(days, s.inSpan)),
    [focus, found, days, s.inSpan],
  );
  const ready = focusReady(s) && (entry === undefined || found !== undefined);
  const main = useFocusScroll(focus, ready, (found ?? -1) >= 0, pinned);
  const list = useRef<HTMLDivElement>(null);
  const shown = useDayWindow(list, days, sheetDayHeight, pinned);
  // Which days have their Versions open and which areas show every row, kept here: a long list
  // unmounts a day scrolled far away, and it comes back as it was left.
  const kept = useMemo<Kept>(() => new Map(), []);
  return (
    <KeyboardScope className={`cls cls-${layout} cls-prs-${links}`} handleKeyDown={journalKeys}>
      <main aria-labelledby="cls-title" ref={main}>
        <h1 className="cls-title" id="cls-title">
          {strings.t("changelog.page.title")}
        </h1>
        {s.failed && <p className="cl-error">{s.failed}</p>}
        {s.builds.length === 0 && !s.failed && <p className="cl-muted">{strings.t("changelog.page.noHistory")}</p>}
        <div className="cls-days" ref={list} onFocus={shown.onFocus}>
          {shown.days.map(({ index, gap }) => {
            const day = days[index]!;
            return (
              <Fragment key={dayKey(day)}>
                {dayGap(gap)}
                <SheetDay
                  index={index}
                  measure={shown.measure}
                  day={day.day}
                  builds={day.builds}
                  s={s}
                  store={store}
                  strings={strings}
                  entry={entry}
                  kept={kept}
                />
              </Fragment>
            );
          })}
          {shown.after > 0 && <div aria-hidden="true" style={{ height: shown.after }} />}
        </div>
      </main>
    </KeyboardScope>
  );
}

/** The days a focus can scroll to (useFocusScroll): those holding the update's builds, else the newest. */
function focusDays(days: { builds: IndexEntry[] }[], inSpan: string[]): number[] {
  if (days.length === 0) return [];
  if (inSpan.length === 0) return [0];
  const span = new Set(inSpan);
  const found: number[] = [];
  for (let index = 0; index < days.length; index += 1) {
    const builds = days[index]!.builds;
    for (let j = 0; j < builds.length; j += 1) {
      if (span.has(builds[j]!.build)) {
        found.push(index);
        break;
      }
    }
  }
  return found.length > 0 ? found : [0];
}

/** How many days useFocusDay reads at once while it looks for the focused change. */
const FOCUS_SEARCH_BATCH = 8;

/** The index of the day holding the change titled `entry` (its title key): the update's days first,
    then every day newest first, loading each day's notes until one lists it (an Updated card row
    or a link may name a change of any day, and a long index draws only the days near the view);
    -1 when no day does; undefined while it looks, and without an `entry`. Looked for once per
    focus (`n`, the click's nonce), not on each render. */
function useFocusDay(
  entry: string | undefined,
  n: string | undefined,
  days: { day: string; builds: IndexEntry[] }[],
  inSpan: string[],
  store: ChangelogStore,
  language: string,
): number | undefined {
  const [found, setFound] = useState<{ key: string; index: number }>();
  const key = entry === undefined ? undefined : `${entry}\n${n ?? ""}`;
  useEffect(() => {
    if (key === undefined || entry === undefined) return undefined;
    let live = true;
    const prioritized = focusDays(days, inSpan);
    const seenDays = new Set<number>(prioritized);
    const order = prioritized.slice();
    for (let index = 0; index < days.length; index += 1) {
      if (!seenDays.has(index)) order.push(index);
    }
    const lists = (index: number) => {
      const { loaded } = store.getSnapshot();
      const dayBuilds = days[index]!.builds;
      const notes: ReleaseNotes[] = [];
      for (let j = 0; j < dayBuilds.length; j += 1) {
        const note = loaded[dayBuilds[j]!.build];
        if (note) notes.push(note);
      }
      const rows = sheetRows(mergedView(notes, language));
      for (let j = 0; j < rows.length; j += 1) {
        if (titleKey(rows[j]!.title) === entry) return true;
      }
      return false;
    };
    void (async () => {
      for (let start = 0; start < order.length; start += FOCUS_SEARCH_BATCH) {
        const batch = order.slice(start, start + FOCUS_SEARCH_BATCH);
        await Promise.all(batch.flatMap((index) => days[index]!.builds.map((b) => store.ensure(b.build))));
        if (!live) return;
        const index = batch.find(lists);
        if (index !== undefined) return setFound({ key, index });
      }
      if (live) setFound({ key, index: -1 });
    })();
    return () => {
      live = false;
    };
  }, [key, entry, days, inSpan, store, language]);
  return found && found.key === key && found.index < days.length ? found.index : undefined;
}

/** About how tall a day is before it is drawn: its date line and its loading placeholder (styles.css
    .cls .clj-placeholder: a 20 px line per row, and per area its line and gap), and the gap under it. */
function sheetDayHeight(day: { builds: IndexEntry[] }): number {
  return 48 + placeholderRows(day.builds) * 20 + placeholderAreas(day.builds) * 28;
}

interface SheetDayProps {
  /** Its place in the day list, which useDayWindow's `measure` reads. */
  index: number;
  measure: (el: Element | null) => void;
  day: string;
  builds: IndexEntry[];
  s: ChangelogSnapshot;
  store: ChangelogStore;
  strings: Strings;
  /** The focused change's title key: its area shows all its rows. */
  entry?: string;
  kept: Kept;
}

/** What a reader opened on the page (a day's Versions, an area's "Show more"), by its key. */
type Kept = Map<string, boolean>;

/** An open state that outlives its day being unmounted: it starts as `kept` remembers it. */
function useKept(kept: Kept, key: string): [boolean, (open: boolean) => void] {
  const [open, setOpen] = useState(() => kept.get(key) ?? false);
  const keep = (next: boolean) => {
    kept.set(key, next);
    setOpen(next);
  };
  return [open, keep];
}

const SheetDay = memo(function SheetDay({
  index,
  measure,
  day,
  builds,
  s,
  store,
  strings,
  entry,
  kept,
}: SheetDayProps) {
  const loaded: ReleaseNotes[] = [];
  let pending = false;
  let installed = false;
  for (let i = 0; i < builds.length; i += 1) {
    const id = builds[i]!.build;
    const notes = s.loaded[id];
    if (notes) loaded.push(notes);
    else if (!s.unavailable[id]) pending = true;
    if (id === s.current) installed = true;
  }
  const rows = sheetRows(mergedView(loaded, strings.language), strings);
  const key = `${day}/${builds[0]!.build}`;
  const [versions, setVersions] = useKept(kept, `${key}/versions`);
  return (
    <section
      className="clj-section cls-day"
      ref={dayRef(measure, loadNear(builds, store, pending))}
      data-index={index}
      aria-label={dayLabel(day, strings.language)}
    >
      <h2 className="cls-date">
        <time dateTime={day}>{dayLabel(day, strings.language)}</time>
        {installed && <span className="cl-installed">{strings.t("changelog.page.current")}</span>}
        <Button
          size="sm"
          variant="ghost"
          className="cls-versions-toggle"
          aria-expanded={versions}
          onClick={() => setVersions(!versions)}
        >
          {strings.t("changelog.build.versions")}
          <span className="cl-count">{builds.length}</span>
        </Button>
      </h2>
      {versions && <SheetBuilds builds={builds} all={s.builds} s={s} store={store} strings={strings} />}
      {pending && rows.length === 0 ? (
        <div
          className="clj-placeholder"
          aria-busy="true"
          style={
            {
              "--cls-rows": placeholderRows(builds),
              "--cls-areas": placeholderAreas(builds),
            } as CSSProperties
          }
        />
      ) : rows.length === 0 ? (
        <Maintenance strings={strings} />
      ) : (
        byArea(rows).map((group) => (
          <SheetArea
            key={group.area ?? ""}
            area={group.area}
            rows={group.items}
            strings={strings}
            entry={entry}
            kept={kept}
            keptKey={`${key}/${group.area ?? "other"}`}
          />
        ))
      )}
    </section>
  );
}, sameSheetDay);

/** A day draws the same when sameDay holds and its Versions list would: the same index and the same
    install state. */
function sameSheetDay(a: SheetDayProps, b: SheetDayProps): boolean {
  return (
    sameDay(a, b) &&
    a.s.builds === b.s.builds &&
    a.s.installs === b.s.installs &&
    a.s.installing === b.s.installing &&
    a.s.installFailed === b.s.installFailed
  );
}

const COMMITS = "https://github.com/manaflow-ai/cmux";

/** A day's builds, newest first: version, commit, changes since the build before it (the next
    older listed one), and Install (Installed for the running build). Install asks once ("Restart
    into it"); a refusal stays under its build. */
export function SheetBuilds({
  builds,
  all,
  s,
  store,
  strings,
}: {
  builds: IndexEntry[];
  all: IndexEntry[];
  s: ChangelogSnapshot;
  store: ChangelogStore;
  strings: Strings;
}) {
  const [asking, setAsking] = useState<string>();
  const places = buildPlaces(all);
  return (
    <ul className="cls-builds">
      {builds.map((b) => {
        const before = all[(places.get(b.build) ?? -1) + 1];
        const failed = s.installFailed?.build === b.build ? s.installFailed.message : undefined;
        return (
          <li className="cls-build" key={b.build} data-build={b.build}>
            <span className="cls-build-version">{b.shortVersion}</span>
            {b.head && (
              <a className="cls-build-link" href={`${COMMITS}/commit/${b.head}`} rel="noreferrer">
                {b.head.slice(0, 7)}
              </a>
            )}
            {b.head && before?.head && (
              <a className="cls-build-link" href={`${COMMITS}/compare/${before.head}...${b.head}`} rel="noreferrer">
                {strings.t("changelog.build.changes")}
              </a>
            )}
            <span className="cls-build-action">
              {b.build === s.current ? (
                <span className="cl-installed">{strings.t("changelog.page.current")}</span>
              ) : !s.installs ? null : s.installing === b.build ? (
                <Button size="sm" variant="ghost" disabled aria-busy="true">
                  {strings.t("changelog.build.installing")}
                </Button>
              ) : asking === b.build ? (
                <Button size="sm" disabled={!!s.installing} onClick={() => void store.install(b.build)}>
                  {strings.t("changelog.build.confirm")}
                </Button>
              ) : (
                <Button size="sm" variant="ghost" disabled={!!s.installing} onClick={() => setAsking(b.build)}>
                  {strings.t("changelog.build.install")}
                </Button>
              )}
            </span>
            {failed && <span className="cls-build-failed">{failed}</span>}
          </li>
        );
      })}
    </ul>
  );
}

const PLACES = new WeakMap<IndexEntry[], Map<string, number>>();

/** Each build's place in the index, read once per index however many days open their Versions. */
function buildPlaces(all: IndexEntry[]): Map<string, number> {
  let places = PLACES.get(all);
  if (!places) {
    places = new Map<string, number>();
    for (let index = 0; index < all.length; index += 1) {
      places.set(all[index]!.build, index);
    }
    PLACES.set(all, places);
  }
  return places;
}

/** An area shows this many changes, then "Show more" (and how many it hides) for the rest. */
export const AREA_ROWS = 6;

function SheetArea({
  area,
  rows,
  strings,
  entry,
  kept,
  keptKey,
}: {
  area?: AreaKey;
  rows: SheetRow[];
  strings: Strings;
  entry?: string;
  kept: Kept;
  keptKey: string;
}) {
  const [open, setOpen] = useKept(kept, keptKey);
  const label = area ? strings.t(`updates.area.${area}`) : strings.t("changelog.page.otherArea");
  // The focused change is never folded away: its area shows every row.
  const focused = entry !== undefined && rows.some((row) => titleKey(row.title) === entry);
  // A fold that would hide one row hides none: the button would take that row's line.
  const shown = open || focused || rows.length <= AREA_ROWS + 1 ? rows : rows.slice(0, AREA_ROWS);
  return (
    <section className="cls-area" aria-label={label} data-area={area ?? "other"}>
      <h3 className="cls-area-head">
        <span className="cls-icon" aria-hidden="true">
          <AreaIcon area={area} />
        </span>
        <span className="cls-area-name">{label}</span>
        <span className="cl-count">{rows.length}</span>
      </h3>
      <ul className="cls-rows">
        {shown.map((row) => (
          <li className="cls-row" key={row.key} data-category={row.category} data-entry={titleKey(row.title)}>
            {KIND_GLYPHS[row.category] && (
              <span className="cls-icon cls-kind" aria-hidden="true">
                <svg viewBox="0 0 20 20" width="14" height="14">
                  {KIND_GLYPHS[row.category]}
                </svg>
              </span>
            )}
            {row.pr === undefined ? (
              <span className="cls-row-title">{row.title}</span>
            ) : (
              <a className="cls-row-title cls-row-link" href={pullURL(row.pr)} rel="noreferrer">
                {row.title}
              </a>
            )}
            {row.line && <span className="cls-row-line">{row.line}</span>}
            {row.pr !== undefined && (
              <span className="cls-row-pr" aria-hidden="true">
                #{row.pr}
              </span>
            )}
            {row.media && <Media media={row.media} className="cls-row-media" strings={strings} />}
          </li>
        ))}
      </ul>
      {shown.length < rows.length && (
        <Button size="sm" variant="ghost" className="cl-more cls-more" onClick={() => setOpen(true)}>
          {strings.t("changelog.page.showMore")}
          <span className="cl-count">{rows.length - shown.length}</span>
        </Button>
      )}
    </section>
  );
}

/** How long the focused row or area stays marked (styles.css .cls-row[data-focus]). */
export const FOCUS_MARK_MS = 1600;

/** Whether the rows a focus may name are on the page: the update's span builds, else the newest
    day's first build, loaded (or known unavailable). */
export function focusReady(s: ChangelogSnapshot): boolean {
  const needed = s.inSpan.length > 0 ? s.inSpan : s.builds.slice(0, 1).map((b) => b.build);
  return needed.length > 0 && needed.every((build) => !!s.loaded[build] || !!s.unavailable[build]);
}

/** Scrolls `focus` into view once per click (its `n`), when `ready`: the first row titled
    `entry` (centered), else the first `area` section (the newest day's, at the top), and marks
    it with `data-focus` for FOCUS_MARK_MS. A click is handled only once its target is on the
    page: when a day lists the entry (`listed`), once that row is; else once the `pinned` days
    (where the area is looked for) are drawn, which a long list does a render after it mounts. Smooth
    unless the page's motion gate or the system asks for less motion. Other renders scroll
    nothing. */
export function useFocusScroll(
  focus: ChangelogFocus | undefined,
  ready: boolean,
  listed: boolean,
  pinned: readonly number[],
) {
  const main = useRef<HTMLElement>(null);
  const handled = useRef<string>(undefined);
  const mark = useRef<{ el: HTMLElement; timer: ReturnType<typeof setTimeout> }>(undefined);
  const [, setVisibleTick] = useState(0);
  const key = focus ? `${focus.area ?? ""}\n${focus.entry ?? ""}\n${focus.n ?? ""}` : undefined;
  useEffect(() => {
    const root = main.current;
    if (!focus || !key || !ready || !root || handled.current === key) return;
    const entry = focus.entry ? titleKey(focus.entry) : undefined;
    const row = entry
      ? [...root.querySelectorAll<HTMLElement>(".cls-row[data-entry]")].find((el) => el.dataset.entry === entry)
      : undefined;
    const area = row
      ? undefined
      : [...root.querySelectorAll<HTMLElement>(".cls-area[data-area]")].find((el) => el.dataset.area === focus.area);
    const target = row ?? area;
    // The days are drawn a render after the list mounts, the focused change's day a render after it
    // is found: until then the focus waits (a change no day lists falls back to its area's section).
    if (!row && (listed || !pinned.every((index) => root.querySelector(`.cls-day[data-index="${index}"]`)))) return;
    if (isPageHidden(root.ownerDocument)) {
      const stop = onPageVisibilityChange((hidden) => {
        if (!hidden) {
          stop();
          setVisibleTick((tick) => tick + 1);
        }
      }, root.ownerDocument);
      if (!isPageHidden(root.ownerDocument)) {
        stop();
        setVisibleTick((tick) => tick + 1);
      }
      return stop;
    }
    handled.current = key;
    if (!target) return;
    target.scrollIntoView?.({ block: row ? "center" : "start", behavior: lessMotion() ? "auto" : "smooth" });
    if (mark.current) {
      clearTimeout(mark.current.timer);
      mark.current.el.removeAttribute("data-focus");
    }
    target.setAttribute("data-focus", "");
    const timer = setTimeout(() => {
      target.removeAttribute("data-focus");
      mark.current = undefined;
    }, FOCUS_MARK_MS);
    mark.current = { el: target, timer };
    // Each render until it is handled: the focused day mounts a render after it is found.
  });
  useEffect(() => () => clearTimeout(mark.current?.timer), []);
  return main;
}

function lessMotion(): boolean {
  const gate = document.documentElement.dataset.cmuxMotion;
  return gate === "off" || gate === "reduced" || prefersReducedMotion(window);
}

/** About how many rows a loading day will have: its highlights as the index counts them, else
    three. The placeholder holds that height, so the days under it barely move when the rows
    arrive (gallery shift baselines nightly-update, nightly-history, many-builds). */
export function placeholderRows(builds: IndexEntry[]): number {
  const highlights = builds.reduce((sum, b) => sum + b.highlights, 0);
  return Math.min(highlights > 0 ? highlights : 3, 60);
}

/** About how many area headers a loading day will draw. With a highlight count, a day's changes
    spread over more areas as it grows, but slower than its rows (real nightly days: 1 change in 1
    area, 3 in 3, 10 in 6, 26 in 9; at most 13, at the 60-row cap); with none, one (a day the
    index counts nothing for has one to four changes in one to four areas, the three-row guess plus
    one header is their mean). The placeholder reserves each header's line and gap (styles.css
    .cls-area), since #32744 grouped a day by area: without them a loaded day came out taller than
    its placeholder and pushed the days under it down (gallery shift rows pages.changelog#sheet,
    #current, #nightly-unpublished). */
export function placeholderAreas(builds: IndexEntry[]): number {
  const highlights = builds.reduce((sum, b) => sum + b.highlights, 0);
  if (highlights <= 0) return 1;
  const rows = placeholderRows(builds);
  return Math.min(rows, Math.ceil(1.6 * Math.sqrt(rows)));
}

export interface SheetRow {
  key: string;
  category: WhatsNewCategory;
  title: string;
  line?: string;
  /** The app area the change is in (areas.ts), none for Other. */
  area?: AreaKey;
  /** Its public manaflow-ai/cmux pull request; none for a change from a private repository. */
  pr?: number;
  /** A curated change's before/after pair, shown under its line; a lone picture stays off the
      sheet, which is one tight line per change. */
  media?: MediaRef;
}

/** A day's rows: its curated changes (hero first, then New, Improved, Fixed, Security), each with
    what its summary's first paragraph adds to the title; with none curated, its readable changes,
    each with its description. Each knows its app area and, when it has a public one, its pull
    request: a curated change's own, else the day's change with the same title. */
export function sheetRows(view: ReleaseView, _strings?: Strings): SheetRow[] {
  const curated = [...(view.hero ? [view.hero] : []), ...view.groups.flatMap((g) => g.items)];
  if (curated.length > 0) {
    const pulls = new Map<string, number>();
    for (const change of view.changes) {
      const pr = publicPullNumber(change.pr);
      if (pr !== undefined && !pulls.has(words(change.title))) pulls.set(words(change.title), pr);
    }
    return curated.map((item) => {
      const line = addedLine(item.title, firstParagraph(item.summary));
      return {
        key: item.id,
        category: item.category,
        title: item.title,
        line,
        area: curatedArea(item.title, item.summary),
        pr: publicPullNumber(item.pr) ?? pulls.get(words(item.title)),
        ...(item.media?.before ? { media: item.media } : {}),
      };
    });
  }
  return view.changes.map((change, index) => ({
    key: `${change.pr ?? ""}:${index}`,
    category: rowKind(change.title),
    title: change.title,
    line: addedLine(change.title, fallbackLine(change.description)),
    area: change.area,
    pr: publicPullNumber(change.pr),
  }));
}

/** Words as two lines compare: lower case, no leading article, no punctuation. */
function words(text: string): string {
  return text
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\s]/gu, " ")
    .replace(/\s+/g, " ")
    .trim()
    .replace(/^(?:the|a|an) /, "");
}

/** A curated change's app area as What's New files it: what its title names, else what its
    summary's first paragraph adds (the Updated card's list groups by the same rule). */
export function curatedArea(title: string, summary: string | undefined): AreaKey | undefined {
  const line = addedLine(title, summary ? firstParagraph(summary) : undefined);
  return areaOf(title) ?? (line ? areaOf(line) : undefined);
}

/** What `line` says beyond `title`: undefined when it only repeats it ("Host pressure warning is
    off by default." under "The host pressure warning is off by default"), its tail when it repeats
    it and goes on ("…; turn it on from the Command Palette." reads "Turn it on from the Command
    Palette."), else the line. */
export function addedLine(title: string, line: string | undefined): string | undefined {
  if (!line) return undefined;
  const head = words(title);
  const body = words(line);
  if (!body || head.includes(body)) return undefined;
  if (!body.startsWith(head)) return line;
  for (const match of line.matchAll(/[;:,—]\s*|\s[-–]\s/g)) {
    if (words(line.slice(0, match.index)) !== head) continue;
    const rest = line.slice(match.index + match[0].length).trim();
    return rest ? rest.charAt(0).toUpperCase() + rest.slice(1) : undefined;
  }
  // It goes on with no clause mark ("Tabs restore after restarting the app." under "The tabs
  // restore"): the whole line says more than the title.
  return line;
}

/** A raw change's description as its row's line: no work-stream codes, no filler ("This build brings
    fixes and improvements."), its first paragraph. */
function fallbackLine(description: string | undefined): string | undefined {
  // The paragraph first: withoutWorkCodes folds line breaks, which would join every paragraph.
  const paragraph = description ? firstParagraph(description) : undefined;
  const plain = paragraph ? withoutWorkCodes(paragraph) : "";
  return plain && !isFiller(plain) ? plain : undefined;
}

/** A description in full as one line: its first paragraph, its line breaks as spaces ("A link
    opens in the pane. Unread dots wait." stays whole; a list under it is left out); undefined when
    empty. The row wraps it rather than cutting it (styles.css .cls-row). */
function firstParagraph(text: string): string | undefined {
  const paragraph = text
    .trim()
    .split(/\n\s*\n|\n\s*[-*•]\s/u)[0]!
    .replace(/\s+/g, " ")
    .trim();
  return paragraph || undefined;
}

/** Each app area's symbol from the app's own SF Symbol set (settings/icons.tsx: 16 pt grid, 1.3
    stroke, never filled), so What's New, the Updated popover and Settings draw one family. Leo
    2026-11-14 on the popover's blobby cloud and its blank Other: "theese are kinda poor looking
    icons and stuff". Every area has one, Other included (test/updatedNotesIcons.test.tsx). */
export const AREA_SYMBOLS: Record<AreaKey | "other", string> = {
  sidebar: "sidebar.left",
  newTab: "plus.square",
  composer: "square.and.pencil",
  cloud: "cloud",
  agentChat: "bubble.left",
  home: "house",
  tabs: "rectangle.tabs",
  terminal: "terminal",
  browser: "globe",
  palette: "command",
  settings: "gearshape",
  updates: "update",
  keyboard: "keyboard",
  panes: "rectangle.split.2x1",
  windows: "macwindow",
  other: "ellipsis.circle",
};

/** An area's symbol at 16 pt, its 1:1 size, so its strokes land on the pixel grid at 1x and 2x. */
export function AreaIcon({ area }: { area?: AreaKey }) {
  return <Icon name={AREA_SYMBOLS[area ?? "other"]} className="area-symbol" />;
}

/** A row's kind in the gutter (styles.css .cls-kind); Improved, the most common, shows none. */
const KIND_GLYPHS: Partial<Record<WhatsNewCategory, ReactNode>> = {
  new: <path d="M10 5v10M5 10h10" />,
  fixed: <path d="M5 10.5l3.2 3.1L15 6.8" />,
  security: <path d="M10 3.5l5.5 2v4.2c0 3.3-2.3 5.6-5.5 6.8-3.2-1.2-5.5-3.5-5.5-6.8V5.5z" />,
};
