// Going back to an earlier build from the Updated card's changes (the hover card beside the
// sidebar). Leo 2026-11-11 asked for a faster, more reliable way back to the previous nightly, and
// a better UI for it. One clear entry, "Go back to nightly 4288034 from Nov 10", under the changes;
// "Other builds" opens the last few builds, each with its date and first change, and Go back on
// the ones this Mac can take. The progress itself shows on the sidebar's notice card (native), which
// names the step; this footer only says it started, or why it did not.
//
// Looks (gallery variants, `footer` ships): `footer`, the entry at the foot of the list with the
// builds behind a disclosure; `header`, a quiet link on the header's line beside What's New; `list`,
// the builds always open with the previous one marked.
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
  followShownScrollerFade,
  markScrolling,
  MINIMAL_SCROLLER_ATTRIBUTE,
  SHOWN_SCROLLER_ATTRIBUTE,
} from "../../scrollers";
import { intl } from "../../ui/intl";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { Strings } from "../shared/i18n";
import type { RecentBuildRow, UpdateGoBack, UpdateSurfaceActions } from "./updateHighlights";
import { cardVersion } from "./UpdateSurfaces";

/** `none` ships: the Updated card has no way back (Lawrence, 2026-11-23); Settings > Channels keeps it. */
export type GoBackLook = "none" | "footer" | "header" | "list";

/** "Nov 10" from `YYYY-MM-DD`, in the page's language; the text as given when it is not a date. */
export function buildDay(date: string, language: string): string {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(date);
  if (!match) return date;
  const day = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3]), 12));
  return intl.DateTimeFormat(language, { month: "short", day: "numeric", timeZone: "UTC" }).format(day);
}

type State = { kind: "idle" } | { kind: "going"; build?: string } | { kind: "failed"; message: string };

/** The way back: one entry, and the recent builds behind it. Nothing when the host offers neither. */
export function GoBack({
  goBack,
  strings,
  actions,
  look = "footer",
  builds: fixedBuilds,
  open: fixedOpen,
  state: fixedState,
  running = false,
}: {
  goBack?: UpdateGoBack | null;
  /** The host says a go-back runs; when it stops without a relaunch (a refused quit), the buttons free. */
  running?: boolean;
  strings: Strings;
  actions: UpdateSurfaceActions;
  look?: GoBackLook;
  /** The list as given (gallery); undefined asks the host when it opens. */
  builds?: RecentBuildRow[];
  /** Holds the list open (gallery stills). */
  open?: boolean;
  /** Holds a state (gallery stills). */
  state?: State;
}) {
  const [open, setOpen] = useState(look === "list");
  const [builds, setBuilds] = useState<RecentBuildRow[] | null>(fixedBuilds ?? null);
  const [buildsFailed, setBuildsFailed] = useState(false);
  const [state, setState] = useState<State>({ kind: "idle" });
  const buildsList = useRef<HTMLUListElement | null>(null);
  const mounted = useRef(true);
  const goingRef = useRef(false);
  const goAttempt = useRef(0);
  const shown = fixedOpen ?? open;
  if (!shown && buildsFailed) setBuildsFailed(false);
  const [prevRunning, setPrevRunning] = useState(running);
  if (prevRunning !== running) {
    setPrevRunning(running);
    if (!running && state.kind === "going") setState({ kind: "idle" });
  }
  const now = fixedState ?? state;
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      goAttempt.current += 1;
      goingRef.current = false;
    };
  }, []);
  useEffect(() => {
    if (!shown) return;
    if (builds || buildsFailed || fixedBuilds || !actions.builds) return;
    let live = true;
    const loadBuilds = actions.builds;
    let reply: Promise<RecentBuildRow[]>;
    try {
      reply = Promise.resolve(loadBuilds());
    } catch (error) {
      reply = Promise.reject(error);
    }
    void reply.then(
      (rows) => {
        if (!live) return;
        setBuildsFailed(false);
        setBuilds(rows);
      },
      () => {
        if (!live) return;
        setBuildsFailed(true);
      },
    );
    return () => {
      live = false;
    };
  }, [shown, builds, buildsFailed, fixedBuilds, actions]);
  // A go-back that ended without the app quitting (the quit refused at its dialog, cmux#41013 review):
  // the host stops saying it runs, so the buttons work again.
  useLayoutEffect(() => {
    if (!running) {
      goAttempt.current += 1;
      goingRef.current = false;
    }
  }, [running]);
  // Inherit the composer scroller fade/near-widen behavior (MarkdownField.tsx followShownScrollerFade)
  // so the rollback list reserves its grab lane and widens smoothly when the pointer approaches it.
  useLayoutEffect(() => {
    const list = shown ? buildsList.current : null;
    if (!list) return undefined;
    return followShownScrollerFade(list);
  }, [shown]);
  // Briefly reveal the thumb when an overflowing build list opens or finishes loading, matching
  // the composer length-change cue and macOS flashScrollers.
  useLayoutEffect(() => {
    const list = shown ? buildsList.current : null;
    if (!list || !builds?.length) return undefined;
    const doc = list.ownerDocument;
    if (!isPageHidden(doc)) {
      if (list.scrollHeight > list.clientHeight + 1) markScrolling(list);
      return undefined;
    }
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      stopVisibility();
      if (list.isConnected && list.scrollHeight > list.clientHeight + 1) markScrolling(list);
    }, doc);
    return stopVisibility;
  }, [shown, builds?.length]);
  if (!actions.goBack || (!goBack && !actions.builds)) return null;
  const go = (build?: string) => {
    if (goingRef.current || !actions.goBack) return;
    goingRef.current = true;
    const id = ++goAttempt.current;
    setState({ kind: "going", build });
    const runGoBack = actions.goBack;
    let reply: Promise<string | null>;
    try {
      reply = Promise.resolve(runGoBack(build));
    } catch (error) {
      reply = Promise.reject(error);
    }
    void reply.then(
      (failure) => {
        if (failure && goAttempt.current === id) goingRef.current = false;
        if (!mounted.current || goAttempt.current !== id) return;
        setState(failure ? { kind: "failed", message: failure } : { kind: "going", build });
      },
      () => {
        if (goAttempt.current === id) goingRef.current = false;
        if (!mounted.current || goAttempt.current !== id) return;
        setState({ kind: "failed", message: strings.t("updates.goBack.failed") });
      },
    );
  };
  // The host's word counts too: a card opened while a go-back runs starts busy (cmux#41013 review).
  const busy = now.kind === "going" || (fixedState === undefined && running);
  const entry = goBack ? (
    <button
      type="button"
      className="wn-goback-entry"
      disabled={busy}
      onClick={() => go()}
      title={goBack.kept ? strings.t("updates.goBack.keptHelp") : strings.t("updates.goBack.downloadHelp")}
    >
      <svg className="wn-goback-glyph" viewBox="0 0 12 12" width="12" height="12" aria-hidden="true">
        <path
          d="M4.5 3 2 5.5 4.5 8M2.4 5.5h4.6a3 3 0 0 1 0 6H6"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.3"
          strokeLinecap="round"
          strokeLinejoin="round"
        />
      </svg>
      <span className="wn-goback-label">
        {busy && (now.kind !== "going" || now.build === undefined) ? strings.t("updates.goBack.going") : goBack.title}
      </span>
    </button>
  ) : null;
  const disclosure = look !== "list" && actions.builds && (
    <button type="button" className="wn-goback-more" aria-expanded={shown} onClick={() => setOpen(!shown)}>
      {strings.t("updates.goBack.otherBuilds")}
      <svg viewBox="0 0 12 12" width="12" height="12" aria-hidden="true" data-open={shown ? "" : undefined}>
        <path d="M3 4.5 6 7.5 9 4.5" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
      </svg>
    </button>
  );
  return (
    <section className="wn-goback" data-look={look} aria-label={strings.t("updates.goBack.section")}>
      {look === "header" ? null : (
        <div className="wn-goback-row">
          {entry}
          {disclosure}
        </div>
      )}
      {now.kind === "failed" && (
        <p className="wn-goback-failure" role="alert">
          {now.message}
        </p>
      )}
      {shown && (
        <ul
          className="wn-goback-builds"
          ref={buildsList}
          aria-label={strings.t("updates.goBack.otherBuilds")}
          {...{ [SHOWN_SCROLLER_ATTRIBUTE]: "", [MINIMAL_SCROLLER_ATTRIBUTE]: "" }}
        >
          {builds === null && !buildsFailed && (
            <li className="wn-goback-loading">{strings.t("updates.goBack.loading")}</li>
          )}
          {builds === null && buildsFailed && (
            <li className="wn-goback-failure" role="alert">
              {strings.t("updates.goBack.failed")}
            </li>
          )}
          {builds?.map((row) => (
            <BuildRow
              key={row.build}
              row={row}
              previous={row.build === goBack?.build}
              strings={strings}
              busy={busy}
              going={busy && now.kind === "going" && now.build === row.build}
              onGo={() => go(row.build)}
            />
          ))}
        </ul>
      )}
    </section>
  );
}

/** The header look's entry: a quiet link on the title's line, beside What's New. */
export function GoBackHeaderLink({
  goBack,
  strings,
  actions,
}: {
  goBack?: UpdateGoBack | null;
  strings: Strings;
  actions: UpdateSurfaceActions;
}) {
  const [busy, setBusy] = useState(false);
  const mounted = useRef(true);
  const inFlight = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      inFlight.current = false;
    };
  }, []);
  if (!goBack || !actions.goBack) return null;
  const runGoBack = actions.goBack;
  const onClick = () => {
    if (inFlight.current) return;
    inFlight.current = true;
    setBusy(true);
    let reply: Promise<string | null>;
    try {
      reply = Promise.resolve(runGoBack());
    } catch (error) {
      reply = Promise.reject(error);
    }
    void reply
      .catch(() => null)
      .finally(() => {
        inFlight.current = false;
        if (mounted.current) setBusy(false);
      });
  };
  return (
    <button
      type="button"
      className="wn-notes-whatsnew wn-goback-headlink"
      disabled={busy}
      onClick={onClick}
      title={goBack.title}
    >
      {strings.t("updates.goBack.short")}
    </button>
  );
}

function BuildRow({
  row,
  previous,
  strings,
  busy,
  going,
  onGo,
}: {
  row: RecentBuildRow;
  previous: boolean;
  strings: Strings;
  busy: boolean;
  going: boolean;
  onGo: () => void;
}) {
  const tag = row.installed
    ? strings.t("updates.goBack.running")
    : row.pulled
      ? strings.t("updates.goBack.pulled")
      : row.kept
        ? strings.t("updates.goBack.kept")
        : null;
  const clickable = row.switchable && !row.installed;
  const body = (
    <>
      <div className="wn-goback-build-head">
        <span className="wn-goback-build-name">{cardVersion(row.version)}</span>
        <span className="wn-goback-build-date">{buildDay(row.date, strings.language)}</span>
        {tag && <span className="wn-goback-build-tag">{tag}</span>}
        {clickable && (
          <span className="wn-goback-build-go">
            {going ? strings.t("updates.goBack.going") : strings.t("updates.goBack.button")}
          </span>
        )}
      </div>
      {row.titles.length > 0 && <div className="wn-goback-build-change">{row.titles[0]}</div>}
    </>
  );
  return (
    <li
      className="wn-goback-build"
      data-installed={row.installed ? "" : undefined}
      data-previous={previous ? "" : undefined}
      data-clickable={clickable ? "" : undefined}
    >
      {clickable ? (
        <button type="button" className="wn-goback-build-row" disabled={busy} onClick={onGo}>
          {body}
        </button>
      ) : (
        <div className="wn-goback-build-row">{body}</div>
      )}
    </li>
  );
}
