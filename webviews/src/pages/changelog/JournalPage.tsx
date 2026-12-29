// Design A, Journal (cx-urd.61; Lawrence 2026-10-11 picked it, 2026-10-12 "improve this UI").
// Nightlies ship many builds a day, most with no change a person would notice, so the page is
// written around days and the update, not builds:
//  - After an update: "What's new since your last update", every human change of the span's
//    builds once (New / Improved / Fixed / Security, a hero when one has media), then every
//    change by area with its pull request, internal work folded "Under the hood". No nightly
//    reel video: a stitched recording of the span's tours showed no change (Leo, 2026-10-31).
//  - Then one section per release day ("Today", "Yesterday", "Oct 6"), its builds merged; the
//    build numbers are small and selectable, never a headline.
//  - A run of builds with no human change says "Maintenance and fixes", never a blank row.
// J and K move between sections. Notes load as a day nears the viewport (the span at once). A long
// index draws only the days on screen and a few either side (useDayWindow), each day redrawn only
// when its own notes or builds change (sameDay).
// The Ledger (u5099, the default) is this page laid out as conductor.build/changelog: each day's
// newest version as a small tag and its date sit sticky in the left margin, the changes beside them.
import { memo, useMemo, useRef, Fragment } from "react";
import { KeyboardScope } from "../../ui/KeyboardScope";
import type { Strings } from "../shared/i18n";
import { dayLabel, groupByDay, mergedView, releaseTitle } from "./model";
import { cardVersion } from "./UpdateSurfaces";
import {
  BuildNumbers,
  ChangesFold,
  Groups,
  Hero,
  Maintenance,
  NotesUnavailable,
  type PartsContext,
} from "./ReleaseParts";
import { SpanNews } from "./SpanNews";
import { dayKey, dayRef, journalKeys, loadNear, sameDay, useDayWindow } from "./journalDays";
import type { ChangelogSnapshot, ChangelogStore } from "./store";
import type { IndexEntry, NewsLayout, ReleaseNotes } from "./types";

export function JournalPage({
  store,
  strings,
  s,
  ledger = false,
  news,
}: {
  store: ChangelogStore;
  strings: Strings;
  s: ChangelogSnapshot;
  ledger?: boolean;
  news?: NewsLayout;
}) {
  const ctx = useMemo<PartsContext>(
    () => ({ strings, onTry: (id) => void store.tryIt(id), rowMedia: ledger, news }),
    [strings, store, ledger, news],
  );
  const { fresh, earlier } = useMemo(() => {
    if (s.inSpan.length === 0) {
      return { fresh: [] as IndexEntry[], earlier: s.builds };
    }
    const span = new Set(s.inSpan);
    const nextFresh: IndexEntry[] = [];
    const nextEarlier: IndexEntry[] | null = s.span ? [] : null;
    for (let i = 0; i < s.builds.length; i += 1) {
      const build = s.builds[i]!;
      if (span.has(build.build)) nextFresh.push(build);
      else if (nextEarlier !== null) nextEarlier.push(build);
    }
    return { fresh: nextFresh, earlier: nextEarlier ?? s.builds };
  }, [s.builds, s.inSpan, s.span]);
  const days = useMemo(() => groupByDay(earlier), [earlier]);
  const list = useRef<HTMLDivElement>(null);
  const shown = useDayWindow(list, days, DAY_HEIGHT);
  return (
    <KeyboardScope className="clw" handleKeyDown={journalKeys}>
      <main aria-label={strings.t("changelog.page.title")}>
        {s.span && <SpanSection s={s} fresh={fresh} ctx={ctx} failed={s.failed} store={store} />}
        <div className={ledger ? "clj cll" : "clj"}>
          {!s.span && s.failed && <p className="cl-error">{s.failed}</p>}
          {!s.span && <h1 className="clj-title">{strings.t("changelog.page.title")}</h1>}
          {!s.span && s.builds.length === 0 && <p className="cl-muted">{strings.t("changelog.page.noHistory")}</p>}
          {s.span && earlier.length > 0 && <div className="clj-marker">{strings.t("changelog.page.earlier")}</div>}
          <div className="clj-days" ref={list} onFocus={shown.onFocus}>
            {shown.days.map(({ index, gap }) => {
              const day = days[index]!;
              return (
                <Fragment key={dayKey(day)}>
                  {dayGap(gap)}
                  <DaySection
                    index={index}
                    measure={shown.measure}
                    day={day.day}
                    builds={day.builds}
                    s={s}
                    store={store}
                    ctx={ctx}
                    ledger={ledger}
                  />
                </Fragment>
              );
            })}
            {shown.after > 0 && <div aria-hidden="true" style={{ height: shown.after }} />}
          </div>
        </div>
      </main>
    </KeyboardScope>
  );
}

/** About how tall a journal day is before it is drawn: its placeholder, date and build numbers. */
const DAY_HEIGHT = 220;

/** The update's own section: what changed from the version before it to this one. It spans the
    tab's width up to a cap (Leo 2026-10-21: "how are you still going this narrow"), above the
    narrower history. */
function SpanSection({
  s,
  fresh,
  ctx,
  failed,
  store,
}: {
  s: ChangelogSnapshot;
  fresh: IndexEntry[];
  ctx: PartsContext;
  failed?: string;
  store: ChangelogStore;
}) {
  const loaded: ReleaseNotes[] = [];
  let pending = false;
  for (let i = 0; i < fresh.length; i += 1) {
    const id = fresh[i]!.build;
    const notes = s.loaded[id];
    if (notes) loaded.push(notes);
    else if (!s.unavailable[id]) pending = true;
  }
  const view = mergedView(loaded, ctx.strings.language);
  const span = s.span!;
  return (
    <section className="clj-section clj-span" data-testid="changelog.sinceLastUpdate" aria-labelledby="clj-span-title">
      {failed && <p className="cl-error">{failed}</p>}
      <h1 className="clj-title" id="clj-span-title">
        {ctx.strings.t("changelog.page.sinceTitle")}
      </h1>
      <div className="cl-builds">
        {span.from ? (
          <>
            <span className="cl-build">{span.from}</span>
            <span aria-hidden="true"> → </span>
          </>
        ) : null}
        <span className="cl-build" data-testid="changelog.updatedTo">
          {span.to}
        </span>
      </div>
      <SectionBody
        view={view}
        pending={pending}
        ctx={ctx}
        // The span's builds are not in the list yet: Try again reads the list again (store.ts `retry`).
        onRetryUnpublished={fresh.length === 0 ? () => void store.retry() : undefined}
        news
      />
    </section>
  );
}

const DaySection = memo(function DaySection({
  index,
  measure,
  day,
  builds,
  s,
  store,
  ctx,
  ledger = false,
}: {
  /** Its place in the day list, which useDayWindow's `measure` reads. */
  index: number;
  measure: (el: Element | null) => void;
  day: string;
  builds: IndexEntry[];
  s: ChangelogSnapshot;
  store: ChangelogStore;
  ctx: PartsContext;
  ledger?: boolean;
}) {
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
  const near = dayRef(measure, loadNear(builds, store, pending));
  const view = mergedView(loaded, ctx.strings.language);
  const title = ledger ? releaseTitle(loaded, ctx.strings.language) : undefined;
  // The release title already names the lead change when it starts with it ("X, and 3 more").
  const heroTitled = !title || !view.hero || !title.startsWith(view.hero.title);
  if (ledger)
    return (
      <section
        className="clj-section cll-release"
        ref={near}
        data-index={index}
        aria-label={dayLabel(day, ctx.strings.language)}
      >
        <div className="cll-gutter">
          <div className="cll-gutter-in">
            <span className="cll-version">{cardVersion(builds[0]!.shortVersion)}</span>
            <time dateTime={day}>{dayLabel(day, ctx.strings.language)}</time>
            {installed && <span className="cl-installed">{ctx.strings.t("changelog.page.current")}</span>}
          </div>
        </div>
        <div className="cll-body">
          {title && <h2 className="cll-title">{title}</h2>}
          <SectionBody view={view} pending={pending} ctx={ctx} heroTitled={heroTitled} />
          {builds.length > 1 && <BuildNumbers builds={builds} />}
        </div>
      </section>
    );
  return (
    <section className="clj-section" ref={near} data-index={index} aria-label={dayLabel(day, ctx.strings.language)}>
      <div className="clj-day-row">
        <h2 className="clj-day">
          <time dateTime={day}>{dayLabel(day, ctx.strings.language)}</time>
        </h2>
        {installed && <span className="cl-installed">{ctx.strings.t("changelog.page.current")}</span>}
      </div>
      <BuildNumbers builds={builds} />
      <SectionBody view={view} pending={pending} ctx={ctx} />
    </section>
  );
}, sameDay);

/** The room the days above a drawn day that are not drawn would take, before it. A plain element in
    the list's own render, not a component around the day: a wrapper would run for every drawn day
    each time the list renders (a note loads, a scroll step), though the day itself is memo. */
export function dayGap(gap: number) {
  return gap > 0 && <div aria-hidden="true" style={{ height: gap }} />;
}

function SectionBody({
  view,
  pending,
  ctx,
  onRetryUnpublished,
  heroTitled = true,
  news = false,
}: {
  view: ReturnType<typeof mergedView>;
  pending: boolean;
  ctx: PartsContext;
  /** Set when the section's builds are not published in the list yet: its line and Try again. */
  onRetryUnpublished?: () => void;
  heroTitled?: boolean;
  /** The update's own section reads as happy news (SpanNews.tsx); a day keeps its hero and lists. */
  news?: boolean;
}) {
  const unpublished = onRetryUnpublished !== undefined;
  // The update waits for every build of its span (they load at once): drawn early, its fold would
  // open on the first build's bare changes and close again when a later build's notes arrive.
  if (pending && (news || (view.count === 0 && view.changes.length === 0)))
    return <div className="clj-placeholder" aria-busy="true" />;
  return (
    <>
      {!news && view.hero && <Hero item={view.hero} ctx={ctx} titled={heroTitled} />}
      {view.count === 0 && view.changes.length === 0 && !unpublished && <Maintenance strings={ctx.strings} />}
      {onRetryUnpublished && <NotesUnavailable strings={ctx.strings} onRetry={onRetryUnpublished} />}
      {news ? <SpanNews view={view} ctx={ctx} /> : <Groups view={view} ctx={ctx} />}
      {/* With no curated notes the changes are the news, so the update opens them. */}
      <ChangesFold
        changes={view.changes}
        hidden={view.underTheHood}
        strings={ctx.strings}
        open={news && view.count === 0}
      />
    </>
  );
}
