import {
  memo,
  startTransition,
  useCallback,
  useEffect,
  useMemo,
  useState,
  Fragment,
  type CSSProperties,
  type FocusEvent,
  type ReactNode,
} from "react";
import type { SchemaRow } from "../schema";
import type { CategoryGroup } from "../categories";
import { locale, text } from "../strings";
import { PHASE1_SUMMARIES, PHASE1_TITLES } from "../phase1Overhaul";
import { APP_LANGUAGE_KEY, LanguageRelaunchRow } from "./LanguageRelaunchRow";
import { SettingRow } from "./SettingRow";
import { MoreOptions } from "./MoreOptions";
import type { ArrangedGroup } from "../rowLevels";
import { GroupHeader } from "./GroupHeader";
import { BackgroundShelf } from "./BackgroundShelf";
import { Card } from "./cardModules";
import { Phase1CustomRow } from "./Phase1Rows";
import { shownRows, useFocusAfterDraw, useNearViewport, type ShownPart } from "../nearViewport";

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
 * search's matches), only the matching groups and rows draw (SearchGroup). With `pageTitle`
 * (a category's page), a group title never repeats it (shownGroupTitle).
 */
export function GroupList({
  groups,
  focus,
  shown,
  eager,
  pageTitle,
  groupHelp,
}: {
  groups: (CategoryGroup | ArrangedGroup)[];
  focus?: string | null;
  shown?: ReadonlySet<string>;
  /** With a search: the matching rows that draw their editors with the search's first render (its
   * last match, which End reaches); the others, and their groups, draw when they show on screen
   * (before that frame paints) or come near the viewport (nearViewport.ts). */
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
  const limit = all ? Number.POSITIVE_INFINITY : Math.max(FIRST_FRAME_ROWS, focusIndex + 1);
  // A search draws only its matching groups and rows; a group far from the viewport is one box
  // (SearchGroup), so a one-letter search that matches 300 rows draws the rows a window shows.
  if (shown)
    return groups.map((group) => {
      const keys = group.rows.filter((row) => shown.has(row.key)).map((row) => row.key);
      if (keys.length === 0) return null;
      const proposed = group as ArrangedGroup;
      return (
        <SearchGroup
          key={group.key}
          group={group}
          title={proposed.untitled ? "" : text(group.title)}
          help={groupHelp?.[group.key]}
          keys={keys.join("\n")}
          eager={eager ? keys.filter((key) => eager.has(key)).join("\n") : keys.join("\n")}
        />
      );
    });
  let before = 0;
  return groups.map((group) => {
    const first = before;
    before += group.rows.length;
    if (first >= limit) return null;
    const rows = group.rows.slice(0, limit - first);
    const proposed = group as ArrangedGroup;
    const title = proposed.untitled ? "" : shownGroupTitle(text(group.title), pageTitle);
    const help = groupHelp?.[group.key];
    return (
      <section className="group" key={group.key} data-group={group.key}>
        <div>
          {title && (help ? <GroupHeader title={title} help={help} /> : <h3 className="group-title">{title}</h3>)}
          <div className="rows">
            {proposed.leadWidget === "updateHero" && (
              <Card card="appUpdate" focus={null} workspace={null} reveal={false} embedded />
            )}
            {proposed.leadWidget === "textSize" && (
              <Card card="textSize" focus={null} workspace={null} reveal={false} embedded />
            )}
            {proposed.leadWidget === "backgroundShelf" && <BackgroundShelf focus={focus} />}
            {proposed.entries
              ? // visible-only-ok: bounded settings section rows
                proposed.entries.map((entry) =>
                  entry.kind === "custom" ? (
                    <Phase1CustomRow key={entry.key} rowKey={entry.key} />
                  ) : (
                    <Fragment key={entry.row.key}>
                      <SettingRow row={entry.row} focused={entry.row.key === focus} />
                      {/* The menus keep the launch language: a Relaunch row under Language while they differ. */}
                      {entry.row.key === APP_LANGUAGE_KEY && <LanguageRelaunchRow />}
                    </Fragment>
                  ),
                )
              : // visible-only-ok: bounded settings section rows
                rows.map((row) => (
                  <Fragment key={row.key}>
                    <SettingRow row={row} focused={row.key === focus} />
                    {/* The menus keep the launch language: a Relaunch row under Language while they differ. */}
                    {row.key === APP_LANGUAGE_KEY && <LanguageRelaunchRow />}
                  </Fragment>
                ))}
            {/* The card's More Options row and the rows it opens (rowLevels.ts). */}
            {proposed.more && proposed.more.length > 0 && <MoreOptions rows={proposed.more} focus={focus} />}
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
const sketchLines = (row: SchemaRow) => {
  const language = locale();
  const kept = sketched.get(row);
  if (kept?.language === language) return kept.lines;
  const lines = String(Math.min(4, 1 + Math.ceil(shownText(row)[1].length / SUMMARY_LINE_CHARS)));
  sketched.set(row, { language, lines });
  return lines;
};
/** Each row's sketch in the page's language, counted once: a one-letter search's groups ask for
 * some 300 on every key. */
const sketched = new WeakMap<SchemaRow, { language: string; lines: string }>();

const edgeOf = (key: string, first: string | undefined, last: string | undefined) =>
  key === first ? (key === last ? "first last" : "first") : key === last ? "last" : undefined;

/** The rows of a group, in order, whose keys `keys` lists (one per line). */
const rowsOf = (group: CategoryGroup | ArrangedGroup, keys: string) => {
  const wanted = new Set(keys.split("\n"));
  return group.rows.filter((row) => wanted.has(row.key));
};

/** Which end of a box the focus came in at: the end a hand-off named (`data-enter`, a category that
 * drew its groups as boxes, useFocusAfterDraw), else from the element the focus left. */
const enteredFrom = (event: FocusEvent<HTMLElement>): "first" | "last" => {
  const named = event.currentTarget.dataset.enter;
  if (named === "first" || named === "last") return named;
  const from = event.relatedTarget;
  const below =
    from instanceof Node &&
    (event.currentTarget.compareDocumentPosition(from) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
  return below ? "last" : "first";
};

/** A sketched category's height (layout.css `.category-sketch`): its matching groups, those with
 * a title, and their rows as a group's box counts them. */
const categorySketchStyle = (groups: (CategoryGroup | ArrangedGroup)[], shown: ReadonlySet<string>) => {
  let count = 0;
  let titled = 0;
  let rows = 0;
  let more = 0;
  for (const group of groups) {
    let matched = 0;
    for (const row of group.rows)
      if (shown.has(row.key)) {
        matched += 1;
        more += Number(sketchLines(row)) - 1;
      }
    if (matched === 0) continue;
    count += 1;
    rows += matched;
    if (!(group as ArrangedGroup).untitled) titled += 1;
  }
  return {
    "--sketch-groups": String(count),
    "--sketch-titled": String(titled),
    "--sketch-rows": String(rows),
    "--sketch-more-lines": String(more),
  } as CSSProperties;
};

/**
 * A category in the search results: its title over its matching groups. Until it holds the
 * search's last row (`eager`) or shows on screen or comes near the viewport, the groups are one empty box about as
 * tall as they are (`.category-sketch`): a one-letter search matches some 25 categories and 80
 * groups, and a box per group still cost the key most of its work for groups no window shows (VM
 * ablation, 2026-12-03: the first letters' p50 60 ms drawing every category's groups, 33 ms drawing
 * two). Up and Down step onto the box (keyboard.ts): its groups draw and the first stop (or the last,
 * when the focus came from below) takes the focus.
 */
export function SearchCategory({
  id,
  eager,
  title,
  groups,
  shown,
  children,
}: {
  id: string;
  eager: boolean;
  title: ReactNode;
  /** The groups the drawn category lists, for the box's height. */
  groups: (CategoryGroup | ArrangedGroup)[];
  shown: ReadonlySet<string>;
  /** The category's groups (and cards), drawn once it is near; with the rows that show on screen as
   * it draws, one key per line ("" for none), which draw with it. */
  children: (onScreen: string) => ReactNode;
}) {
  const [drawn, setDrawn] = useState(eager);
  if (eager && !drawn) setDrawn(true);
  const [onScreen, setOnScreen] = useState("");
  // The box's share on screen names the rows that show as it draws: they draw in the same render,
  // not a layout later.
  const keys = useMemo(
    () => groups.flatMap((group) => group.rows.filter((row) => shown.has(row.key)).map((row) => row.key)),
    [groups, shown],
  );
  const draw = useCallback(
    (part?: ShownPart) => {
      setOnScreen(shownRows(keys, part));
      setDrawn(true);
    },
    [keys],
  );
  const near = useNearViewport<HTMLElement>(!drawn, draw);
  const handOff = useFocusAfterDraw(drawn, near, "[data-row-key], .search-slot[data-sketch], [data-group-sketch]");
  return (
    <section ref={near} className="result-section" data-section={id} data-open="">
      {title}
      {drawn ? (
        children(onScreen)
      ) : (
        <div
          className="category-sketch"
          data-group-sketch=""
          data-category-sketch=""
          tabIndex={-1}
          style={categorySketchStyle(groups, shown)}
          onFocus={(event) => {
            if (event.target !== event.currentTarget) return;
            handOff(enteredFrom(event));
            setDrawn(true);
          }}
        />
      )}
    </section>
  );
}

/** A sketched group's height (layout.css `.group-sketch`): its rows, and the detail lines past each one's first. */
const groupSketchStyle = (rows: SchemaRow[]) =>
  ({
    "--sketch-rows": String(rows.length),
    "--sketch-more-lines": String(rows.reduce((sum, row) => sum + Number(sketchLines(row)) - 1, 0)),
  }) as CSSProperties;

/**
 * A group in the search results: its matching rows (`keys`, one per line) under its title. Until it
 * holds the search's last row (`eager`) or shows on screen or comes near the viewport, its card is one empty
 * box about as tall as its rows (`.group-sketch`): a one-letter search matches some 80 groups and
 * 300 rows, and a slot per row cost the key 25 ms in the app, most of them for rows no window shows.
 * Up and Down step onto the box (keyboard.ts): it draws its rows and hands the focus to the first
 * one, or to the last when the focus came from below. A keystroke draws a group again only when its
 * matching rows or its first rows change; a drawn group's slots draw again only for a changed edge
 * (SearchSlot). The search's marks are no props: the marked texts read the query (Highlight).
 */
const SearchGroup = memo(function SearchGroup({
  group,
  title,
  help,
  keys,
  eager,
}: {
  group: CategoryGroup | ArrangedGroup;
  title: string;
  help: string | undefined;
  keys: string;
  /** The group's rows that draw at once (the search's last row), one per line; empty for none. */
  eager: string;
}) {
  const rows = useMemo(() => rowsOf(group, keys), [group, keys]);
  const sketchStyle = useMemo(() => groupSketchStyle(rows), [rows]);
  const [onScreen, setOnScreen] = useState("");
  const first = useMemo(
    () => new Set([...(eager ? eager.split("\n") : []), ...(onScreen ? onScreen.split("\n") : [])]),
    [eager, onScreen],
  );
  const [drawn, setDrawn] = useState(eager !== "");
  if (eager !== "" && !drawn) setDrawn(true);
  // The box's share on screen names the rows that show as it draws: they draw in the same render.
  const draw = useCallback(
    (part?: ShownPart) => {
      setOnScreen(
        shownRows(
          rows.map((row) => row.key),
          part,
        ),
      );
      setDrawn(true);
    },
    [rows],
  );
  const near = useNearViewport<HTMLElement>(!drawn, draw);
  const handOff = useFocusAfterDraw(drawn, near, "[data-row-key], .search-slot[data-sketch]");
  const firstKey = rows[0]?.key;
  const lastKey = rows[rows.length - 1]?.key;
  return (
    <section ref={near} className="group" data-group={group.key} data-open="">
      <div>
        {title && (help ? <GroupHeader title={title} help={help} /> : <h3 className="group-title">{title}</h3>)}
        <div className="rows">
          {drawn ? (
            // visible-only-ok: a drawn group is near the viewport; its rows draw their editors there (SearchSlot)
            rows.map((row) => (
              <SearchSlot
                key={row.key}
                row={row}
                eager={first.has(row.key)}
                edge={edgeOf(row.key, firstKey, lastKey)}
              />
            ))
          ) : (
            <div
              className="group-sketch"
              data-group-sketch=""
              tabIndex={-1}
              style={sketchStyle}
              onFocus={(event) => {
                if (event.target !== event.currentTarget) return;
                handOff(enteredFrom(event));
                setDrawn(true);
              }}
            />
          )}
        </div>
      </div>
    </section>
  );
});

/**
 * A matching row's slot in a drawn search group. Its editor draws once the row is the search's last
 * row (`eager`), on screen or near the viewport; until then the slot is the row's sketch (sketchLines),
 * about as tall as the row, so rows drawing above the viewport move nothing under it. Its props are
 * the row and plain values, so a keystroke draws only the slots whose edge changed.
 */
const SearchSlot = memo(function SearchSlot({
  row,
  eager,
  edge,
}: {
  row: SchemaRow;
  eager: boolean;
  edge: string | undefined;
}) {
  const [drawn, setDrawn] = useState(eager);
  if (eager && !drawn) setDrawn(true);
  const draw = useCallback(() => setDrawn(true), []);
  const near = useNearViewport<HTMLDivElement>(!drawn, draw);
  // Up/Down step onto a sketch (keyboard.ts): it draws its row at once and hands it the focus.
  const handOff = useFocusAfterDraw(drawn, near, "[data-row-key]");
  return (
    <div
      ref={near}
      className="search-slot"
      data-open=""
      data-edge={edge}
      data-sketch={drawn ? undefined : sketchLines(row)}
      tabIndex={drawn ? undefined : -1}
      onFocus={
        drawn
          ? undefined
          : (event) => {
              if (event.target !== event.currentTarget) return;
              handOff("first");
              setDrawn(true);
            }
      }
    >
      {drawn && <SettingRow row={row} searching lazyEditor />}
    </div>
  );
});
