import {
  memo,
  useCallback,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type ComponentProps,
  type ReactNode,
} from "react";
import { type AnyRouter, createLink } from "@tanstack/react-router";
import { useDevBuild, useSettingsSelector } from "../context";
import { categories, categoryRows, shownSidebarSections, type Category, type SidebarSection } from "../categories";
import { settingsFileName } from "../format";
import { Icon } from "../icons";
import type { SettingsState } from "../store";
import { managedOf } from "../store";
import { t, text } from "../strings";
import { isExperimentalCategory, useBetaChips } from "../betaChips";
import { BetaChip } from "./BetaChip";
import { followScrollEdges } from "../../../ui/scrollEdges";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { followStripWheel, revealInStrip } from "./sectionStrip";
import { useReleaseFlag } from "../../../experiments/releaseFlags";

type Mark = "warning" | "lock";

/** Each category's row keys, read once: the schema does not change while the page is open. */
let categoryKeys: ReadonlyArray<readonly [string, readonly string[]]> | null = null;

/** The badges the sidebar shows, by category: a problem (warning) before a managed key (lock).
 * They read only the diagnostics, the rows and the managed keys, so the last answer stands while
 * those stay the same: a store change elsewhere (a host list, Models, Accounts) scans nothing and
 * gives the same object, and the sidebar does not render. */
let lastMarks: {
  diagnostics: SettingsState["diagnostics"];
  rows: SettingsState["rows"];
  managed: SettingsState["managed"];
  marks: ReadonlyMap<string, Mark>;
} | null = null;

function sidebarMarks(state: SettingsState): ReadonlyMap<string, Mark> {
  const { diagnostics, rows, managed } = state;
  if (lastMarks && lastMarks.diagnostics === diagnostics && lastMarks.rows === rows && lastMarks.managed === managed)
    return lastMarks.marks;
  if (categoryKeys === null)
    categoryKeys = categories.map((category) => [category.id, categoryRows(category.id).map((row) => row.key)]);
  const marks = new Map<string, Mark>();
  for (let c = 0; c < categoryKeys.length; c += 1) {
    const [id, keys] = categoryKeys[c]!;
    let hasWarning = false;
    for (let i = 0; i < keys.length; i += 1) {
      if (diagnostics.has(keys[i]!)) {
        hasWarning = true;
        break;
      }
    }
    if (hasWarning) {
      marks.set(id, "warning");
      continue;
    }
    for (let i = 0; i < keys.length; i += 1) {
      if (managedOf(state, keys[i]!) !== null) {
        marks.set(id, "lock");
        break;
      }
    }
  }
  lastMarks = { diagnostics, rows, managed, marks };
  return marks;
}

function sameMarks(a: ReadonlyMap<string, Mark>, b: ReadonlyMap<string, Mark>): boolean {
  if (a.size !== b.size) return false;
  for (const [id, mark] of a) if (b.get(id) !== mark) return false;
  return true;
}

const hostFileName = (state: SettingsState) => settingsFileName(state.host);

/** Category-specific icon overrides so every sidebar entry has a distinct, crisp vector glyph. */
const CATEGORY_ICON_OVERRIDES: Readonly<Record<string, string>> = {
  developer: "key",
};

/** Preload hook kept for mount.tsx compatibility; sidebar icons now render inline vector SVGs
 * directly with zero async image pop-in. */
export function preloadCategorySymbols(_symbols: Iterable<string>): Promise<void> {
  return Promise.resolve();
}

/** A category's icon: unified 16×16 1.4px vector stroke glyph (Codex / Aside / Linear craft),
 * rendered inline in currentColor so every build and theme shows crisp icons on frame one. */
function CategoryIcon({ categoryId, symbol }: { categoryId: string; symbol: string }) {
  return <Icon name={CATEGORY_ICON_OVERRIDES[categoryId] ?? symbol} />;
}

const BADGE_TEXT = {
  lock: "settingsPage.managed",
  update: "settingsWindow.harnesses.attention",
} as const;

// The shown category marks its row (`current`), never the router's own active match.
const SectionLink = createLink(function SectionAnchor({
  currentPage,
  children,
  ...props
}: ComponentProps<"a"> & { currentPage: boolean }) {
  return (
    <a {...props} aria-current={currentPage ? "page" : undefined}>
      <span className="section-link-content">{children}</span>
    </a>
  );
});

/** The category list: icon, name, and a badge for problems (warning), managed keys (lock) or an
 * agent CLI that is outdated or signed out (update). Each entry is a router link: hover or keyboard
 * focus preloads its section (the router's `defaultPreload: "intent"`), a click navigates.
 * `current` marks the shown category (null while searching); the link's own active match is exact,
 * so it never marks a section the page is not showing. The last section, More, starts closed (one
 * settings area, David Beyer 2026-11-20: Settings felt overwhelming), so the top level stays short;
 * it opens on a click, and while one of its categories is shown. */
export const SectionList = memo(function SectionList({
  current,
  onSelect,
  hidden = false,
}: {
  current: string | null;
  onSelect: (section: string) => void;
  /** Hidden while a search shows its results in its place (SettingsApp): it stays mounted, so the
   * key that ends the search draws no list (searchKeepsList.test). */
  hidden?: boolean;
}) {
  // The sidebar reads three parts of the page's state, each on its own, so it renders only when one
  // of them changes, not on every store change.
  const devBuild = useDevBuild();
  // cmux Cloud's categories hide and show with its release flag (categories.ts categoryHidden).
  useReleaseFlag("cloudRelease");
  const fileName = useSettingsSelector(hostFileName);
  const marks = useSettingsSelector(sidebarMarks, sameMarks);
  const betaChips = useBetaChips();
  // A narrow pane's strip (sectionStrip.ts): its edges fade where categories are past them, a wheel
  // scrolls it sideways, and the shown category scrolls into view.
  const strip = useRef<HTMLElement | null>(null);
  const stopStrip = useRef<(() => void) | undefined>(undefined);
  const stripRef = useCallback((node: HTMLElement | null) => {
    stopStrip.current?.();
    stopStrip.current = undefined;
    strip.current = node;
    if (!node) return;
    const stopWheel = followStripWheel(node);
    const canObserveEdges = typeof ResizeObserver === "function" && typeof MutationObserver === "function";
    const doc = node.ownerDocument;
    let stopEdges: (() => void) | undefined;
    const syncEdges = (pageHidden: boolean) => {
      if (!canObserveEdges) return;
      if (pageHidden) {
        stopEdges?.();
        stopEdges = undefined;
      } else if (!stopEdges) {
        stopEdges = followScrollEdges(node, "x");
      }
    };
    syncEdges(isPageHidden(doc));
    const stopVisibility =
      canObserveEdges && doc && typeof doc.addEventListener === "function"
        ? onPageVisibilityChange(syncEdges, doc)
        : undefined;
    stopStrip.current = () => {
      stopVisibility?.();
      stopEdges?.();
      stopEdges = undefined;
      stopWheel();
    };
  }, []);
  // Also as the list shows again after a search: a result may have opened another category while
  // the list was hidden, where the strip has no size to scroll in.
  useEffect(() => {
    if (hidden) return;
    const node = strip.current;
    const link = node?.querySelector<HTMLElement>(".section-link[aria-current]");
    if (node && link) revealInStrip(node, link);
  }, [current, hidden]);
  const link = (category: Category) => {
    const mark = marks.get(category.id) ?? null;
    return (
      <SectionEntry
        key={category.id}
        category={category}
        currentPage={category.id === current}
        beta={betaChips && isExperimentalCategory(category.id)}
        mark={mark}
        markLabel={mark === "warning" ? t("settingsPage.problems", fileName) : mark ? t(BADGE_TEXT[mark]) : ""}
        onSelect={onSelect}
      />
    );
  };
  // Each run of categories sits under its small header (Look and Feel, AI, ...), the layout the
  // Swift `SettingsPageLayout.sidebarSections` exports; the lead run (General, Updates) has none.
  return (
    <nav ref={stripRef} className="section-list" aria-label={t("settingsPage.sections")} hidden={hidden}>
      {shownSidebarSections(devBuild).map(({ section, categories }) =>
        section.collapsed ? (
          <CollapsedSection
            key={section.id}
            section={section}
            holdsCurrent={categories.some((category) => category.id === current)}
            listHidden={hidden}
          >
            {categories.map(link)}
          </CollapsedSection>
        ) : (
          <div
            key={section.id}
            className="sidebar-section"
            data-sidebar-section={section.id}
            // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a labelled group of sidebar links; a fieldset would bring its own box and form semantics
            role="group"
            aria-labelledby={section.title ? `sidebar-section-${section.id}` : undefined}
          >
            {section.title && (
              <h3 className="sidebar-section-title" id={`sidebar-section-${section.id}`}>
                {text(section.title)}
              </h3>
            )}
            {categories.map(link)}
          </div>
        ),
      )}
    </nav>
  );
});

const SECTION_ACTIVE_OPTIONS = { exact: true } as const;
const SECTION_ACTIVE_PROPS = {} as const;

/** One category's link. A memo: a search's first key (and the key that ends it) unmarks the shown
 * category, which drew all ~30 router links again for the one whose mark changed (each builds its
 * location: Chromium profile, 2026-12-03). */
const SectionEntry = memo(function SectionEntry({
  category,
  currentPage,
  beta,
  mark,
  markLabel,
  onSelect,
}: {
  category: Category;
  currentPage: boolean;
  beta: boolean;
  mark: "warning" | "lock" | null;
  markLabel: string;
  onSelect: (section: string) => void;
}) {
  const params = useMemo(() => ({ section: category.id }), [category.id]);
  const handleClick = useCallback(() => onSelect(category.id), [onSelect, category.id]);
  return (
    <SectionLink<AnyRouter, string, string>
      to="/settings/$section"
      params={params}
      activeOptions={SECTION_ACTIVE_OPTIONS}
      activeProps={SECTION_ACTIVE_PROPS}
      className="section-link"
      draggable={false}
      data-section-link={category.id}
      currentPage={currentPage}
      onClick={handleClick}
    >
      <span className="section-icon" data-category={category.id}>
        <CategoryIcon categoryId={category.id} symbol={category.symbol} />
      </span>
      <span className="section-name">{text(category.title)}</span>
      {beta && <BetaChip />}
      {mark && (
        <span className={`badge badge-${mark}`} data-badge={mark}>
          <Icon name={mark} />
          <span className="visually-hidden">{markLabel}</span>
        </span>
      )}
    </SectionLink>
  );
});

/**
 * A section drawn closed (More): its header is a button with the count of its categories and a
 * chevron, and its links open below it in place, the way a card's More Options does. It opens on a
 * click, and whenever one of its categories is shown (a link, search, the host), so the shown page's
 * row is never hidden; a person can still close it. Closed, its links are inert: no Tab stop.
 */
function CollapsedSection({
  section,
  holdsCurrent,
  listHidden,
  children,
}: {
  section: SidebarSection;
  holdsCurrent: boolean;
  /** The list is hidden while a search shows; as it shows again the section opens as it would on a
   * fresh list: open only while it holds the shown category. */
  listHidden: boolean;
  children: ReactNode;
}) {
  const id = useId();
  const [open, setOpen] = useState(holdsCurrent);
  const [held, setHeld] = useState(holdsCurrent);
  const [wasHidden, setWasHidden] = useState(listHidden);
  if (wasHidden !== listHidden) {
    setWasHidden(listHidden);
    if (!listHidden && open !== holdsCurrent) setOpen(holdsCurrent);
  }
  if (held !== holdsCurrent) {
    setHeld(holdsCurrent);
    if (holdsCurrent && !open) setOpen(true);
  }
  // The shown categories (a DEV-only one is gone outside DEV builds).
  const count = Array.isArray(children) ? children.length : 1;
  return (
    <div
      className="sidebar-section sidebar-section-collapsible"
      data-sidebar-section={section.id}
      data-open={open ? "" : undefined}
    >
      <button
        type="button"
        className="sidebar-more"
        aria-expanded={open}
        aria-controls={`${id}-links`}
        id={`${id}-header`}
        onClick={() => setOpen(!open)}
      >
        <span className="sidebar-more-label">{text(section.title)}</span>
        <span className="sidebar-more-count" aria-hidden="true">
          {count}
        </span>
        <Icon name="chevron" className="sidebar-more-chevron" />
      </button>
      <div
        className="sidebar-more-links"
        id={`${id}-links`}
        data-open={open ? "" : undefined}
        inert={!open}
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a labelled group of sidebar links; a fieldset would bring its own box and form semantics
        role="group"
        aria-labelledby={`${id}-header`}
      >
        <div className="sidebar-more-rows">{children}</div>
      </div>
    </div>
  );
}
