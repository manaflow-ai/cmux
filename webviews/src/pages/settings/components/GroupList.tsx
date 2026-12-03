import { memo, startTransition, useCallback, useEffect, useLayoutEffect, useState, Fragment } from "react";
import type { SchemaRow } from "../schema";
import type { CategoryGroup } from "../categories";
import { locale, text } from "../strings";
import { PHASE1_SUMMARIES, PHASE1_TITLES } from "../phase1Overhaul";
import { APP_LANGUAGE_KEY, LanguageRelaunchRow } from "./LanguageRelaunchRow";
import { SettingRow } from "./SettingRow";
import { markingQuery } from "./markingQuery";
import { MoreOptions } from "./MoreOptions";
import type { ArrangedGroup } from "../rowLevels";
import { GroupHeader } from "./GroupHeader";
import { BackgroundShelf } from "./BackgroundShelf";
import { Card } from "./cardModules";
import { Phase1CustomRow } from "./Phase1Rows";
import { useNearViewport } from "../nearViewport";

/** Rows a category draws in its first frame: more than a tall window shows. */
const FIRST_FRAME_ROWS = 24;

/**
 * Whether this document has drawn a category yet. The first one draws whole: the host shows it only
 * once its first screen is in (paintGate.ts), and when the transition that adds the rest lost the
 * race with the user's values, the first frame shown had 24 rows and a short page that then grew
 * (test/settings-open-frames.test.ts). Opening another category later still draws 24 rows first.
 */
let drewFirstCategory = false;

/** The next category drawn draws whole, as the first does: a language change draws the shown
 * category again (SettingsPage), and a page cut to 24 rows would shorten under its scroll offset. */
export function drawNextCategoryWhole(): void {
  drewFirstCategory = false;
}

/**
 * A group's title as its page draws it (leo-workspace design/settings.md, "No title repeats its
 * page's"): none when it is the page's own title (Updates > "Updates"), and only what follows when
 * it starts with the page's title and a colon (Updates > "Updates: Advanced" reads "Advanced").
 * Search results pass no page title: there a group's whole title is the context.
 */
export function shownGroupTitle(title: string, pageTitle?: string): string {
  if (!pageTitle) return title;
  const page = pageTitle.trim().toLocaleLowerCase();
  const own = title.trim();
  if (own.toLocaleLowerCase() === page) return "";
  const head = own.slice(0, page.length).toLocaleLowerCase();
  const rest = own.slice(page.length).match(/^\s*[:：]\s*(.+)$/u);
  return head === page && rest ? rest[1] : own;
}

/**
 * Rows under their group titles, separated by spacing and hairlines; no fills. With `shown` (a
 * filter), rows and groups outside it hide in place instead of unmounting. With `pageTitle`
 * (a category's page), a group title never repeats it (shownGroupTitle).
 */
export function GroupList({
  groups,
  query,
  focus,
  shown,
  eager,
  pageTitle,
  groupHelp,
}: {
  groups: (CategoryGroup | ArrangedGroup)[];
  query?: string;
  focus?: string | null;
  shown?: ReadonlySet<string>;
  /** With a filter: the matching rows that draw their editors in the search's first frame (those a
   * window shows first); the others draw theirs when they come near the viewport. */
  eager?: ReadonlySet<string>;
  /** The category page's own title; its groups' titles leave it out (shownGroupTitle). */
  pageTitle?: string;
  groupHelp?: Readonly<Record<string, string>>;
}) {
  // Opening a category draws the rows a window can show (and the focused one) at once and the
  // rest in a transition after that frame, so a 123-row category opens at the cost of 24 rows.
  const focusIndex = focus ? groups.flatMap((group) => group.rows).findIndex((row) => row.key === focus) : -1;
  const [all, setAll] = useState(() => !drewFirstCategory);
  useEffect(() => {
    drewFirstCategory = true;
    if (!all) startTransition(() => setAll(true));
  }, [all]);
  const limit = shown || all ? Number.POSITIVE_INFINITY : Math.max(FIRST_FRAME_ROWS, focusIndex + 1);
  let before = 0;
  return groups.map((group) => {
    const first = before;
    before += group.rows.length;
    if (first >= limit) return null;
    const rows = group.rows.slice(0, limit - first);
    const open = !shown || group.rows.some((row) => shown.has(row.key));
    const proposed = group as ArrangedGroup;
    const title = proposed.untitled ? "" : shownGroupTitle(text(group.title), pageTitle);
    const help = groupHelp?.[group.key];
    // The card's first and last shown rows take its rounded edges (layout.css `data-edge`).
    let firstShown: string | undefined;
    let lastShown: string | undefined;
    if (shown)
      for (const row of rows)
        if (shown.has(row.key)) {
          firstShown ??= row.key;
          lastShown = row.key;
        }
    return (
      <section
        className="group"
        key={group.key}
        data-group={group.key}
        data-open={shown && open ? "" : undefined}
        hidden={shown && !open ? true : undefined}
      >
        <div>
          {title && (help ? <GroupHeader title={title} help={help} /> : <h3 className="group-title">{title}</h3>)}
          <div className="rows">
            {!shown && proposed.leadWidget === "updateHero" && (
              <Card card="appUpdate" focus={null} workspace={null} reveal={false} embedded />
            )}
            {!shown && proposed.leadWidget === "textSize" && (
              <Card card="textSize" focus={null} workspace={null} reveal={false} embedded />
            )}
            {!shown && proposed.leadWidget === "backgroundShelf" && <BackgroundShelf focus={focus} />}
            {!shown && proposed.entries
              ? // visible-only-ok: bounded settings section rows
                proposed.entries.map((entry) =>
                  entry.kind === "custom" ? (
                    <Phase1CustomRow key={entry.key} rowKey={entry.key} />
                  ) : (
                    <Fragment key={entry.row.key}>
                      <SettingRow row={entry.row} query={query} focused={entry.row.key === focus} />
                      {/* The menus keep the launch language: a Relaunch row under Language while they differ. */}
                      {entry.row.key === APP_LANGUAGE_KEY && <LanguageRelaunchRow />}
                    </Fragment>
                  ),
                )
              : // visible-only-ok: bounded settings section rows
                rows.map((row) =>
                  shown ? (
                    <SearchSlot
                      key={row.key}
                      row={row}
                      open={shown.has(row.key)}
                      eager={eager?.has(row.key) ?? true}
                      edge={edgeOf(row.key, firstShown, lastShown)}
                      // Only the terms the row's title, summary or key show: a row outside the filter,
                      // or one matched on its help or keywords alone, highlights nothing, so its props
                      // stay equal and it skips the keystroke's render.
                      query={shown.has(row.key) ? markingQuery(query ?? "", shownText(row)) : undefined}
                    />
                  ) : (
                    <Fragment key={row.key}>
                      <SettingRow row={row} query={query} focused={row.key === focus} />
                      {/* The menus keep the launch language: a Relaunch row under Language while they differ. */}
                      {row.key === APP_LANGUAGE_KEY && <LanguageRelaunchRow />}
                    </Fragment>
                  ),
                )}
            {/* The card's More Options row and the rows it opens (rowLevels.ts). */}
            {!shown && proposed.more && proposed.more.length > 0 && <MoreOptions rows={proposed.more} focus={focus} />}
          </div>
        </div>
      </section>
    );
  });
}

/** What a search result shows of its row, as SettingRow draws it: title, summary and key. */
const shownText = (row: SchemaRow) => {
  const isEnglish = locale() === "en";
  return [
    (isEnglish ? PHASE1_TITLES[row.key] : undefined) ?? text(row.title),
    (isEnglish ? PHASE1_SUMMARIES[row.key] : undefined) ?? (row.summary ? text(row.summary) : ""),
    row.key,
  ];
};

/** Characters of a row's summary on one line, about: what a sketch counts its summary's lines by. */
const SUMMARY_LINE_CHARS = 64;

/**
 * A search result not drawn yet is a sketch: its slot alone, about as tall as the row (its title
 * line, its key line and its summary's lines, counted from its length: `data-sketch`, layout.css),
 * with no element and no text inside. A one-letter search sketches some 200 rows; laying out their
 * words cost the key 40 ms in the app.
 */
const sketchLines = (row: SchemaRow) =>
  String(Math.min(4, 1 + Math.ceil(shownText(row)[1].length / SUMMARY_LINE_CHARS)));

const edgeOf = (key: string, first: string | undefined, last: string | undefined) =>
  key === first ? (key === last ? "first last" : "first") : key === last ? "last" : undefined;

/**
 * A row's slot in the search results: shown while the row matches, hidden in place while it does
 * not, with no motion (a keystroke changes the results at once). Its editor draws while the row
 * matches, once it is among the search's first rows (`eager`) or near the viewport; until then the
 * slot is the row's sketch (sketchLines), about as tall as the row, so rows drawing above the viewport
 * move nothing under it. So the rows drawn are the matching ones a window shows,
 * whatever earlier searches drew. Its props are the row and plain values, so a keystroke draws only
 * the slots whose match, edge or highlight changed.
 */
const SearchSlot = memo(function SearchSlot({
  row,
  open,
  eager,
  edge,
  query,
}: {
  row: SchemaRow;
  open: boolean;
  eager: boolean;
  edge: string | undefined;
  query: string | undefined;
}) {
  const [drawn, setDrawn] = useState(false);
  if (open && eager && !drawn) setDrawn(true);
  // A row that stops matching drops its editor: a later key that shows many rows (one letter) never
  // draws again every row an earlier search drew.
  if (!open && drawn) setDrawn(false);
  const draw = useCallback(() => setDrawn(true), []);
  const near = useNearViewport<HTMLDivElement>(open && !drawn, draw);
  // Up/Down step onto a sketch (keyboard.ts): it draws its row at once and hands it the focus.
  const sketched = open && !drawn;
  const [handOff, setHandOff] = useState(false);
  useLayoutEffect(() => {
    if (!handOff || !drawn) return;
    setHandOff(false);
    near.current?.querySelector<HTMLElement>("[data-row-key]")?.focus();
  }, [handOff, drawn, near]);
  return (
    <div
      ref={near}
      className="search-slot"
      data-open={open ? "" : undefined}
      data-edge={edge}
      data-sketch={sketched ? sketchLines(row) : undefined}
      tabIndex={sketched ? -1 : undefined}
      onFocus={
        sketched
          ? (event) => {
              if (event.target !== event.currentTarget) return;
              setHandOff(true);
              setDrawn(true);
            }
          : undefined
      }
      hidden={!open}
    >
      {drawn && <SettingRow row={row} query={query} searching={open} filtered={!open} />}
    </div>
  );
});
