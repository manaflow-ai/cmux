// The Bookmarks page (`cmux-page://cmux.bookmarks/`), the Swift manager's (CmuxNextBookmarks
// BookmarkManagerView) behavior on the web: a folder tree beside the folder's list, search with
// folder paths, multi-select, drag to reorder or file, context menus and the editor. State lives
// in `BookmarksStore`; this file only renders it and turns plain keys, clicks and drops into store
// intents. Cmd/Ctrl chords never reach page handlers.
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type DragEvent,
  type KeyboardEvent,
  type MouseEvent,
  memo,
} from "react";
import { useStableHandlers } from "../../agent-session/acpmux/stableHandlers";
import { Breadcrumbs } from "../../ui/Breadcrumbs";
import { SplitEdge } from "../../ui/SplitEdge";
import { ConnectionChip } from "../../ui/ConnectionChip";
import { useConnectionQuiet } from "../../ui/lasting";
import { Tree, useTreeLineCache } from "../../ui/Tree";
import { VirtualList } from "../../ui/VirtualList";
import { isPageHidden } from "../../ui/visibleInterval";
import { PageMenu, type PageMenuItem } from "../shared/PageMenu";
import type { Strings } from "../shared/i18n";
import { BookmarkEditor } from "./BookmarkEditor";
import {
  displayURL,
  dropInto,
  dropOnRow,
  folderPath,
  folderTrail,
  hasSubfolders,
  iconKey,
  isRoot,
  moveSelection,
  PATH_SEPARATOR,
  treeRows,
  urlCount,
  type RootTitles,
} from "./model";
import type { BookmarksSnapshot, BookmarksStore, RowIcon } from "./store";
import { FolderGlyph, GlobeGlyph } from "./glyphs";
import type { Bookmark } from "./types";
import { WithFacts, type FactsTrigger } from "../../agent-session/acpmux/chips/FactsHoverCard";
import { linkClick } from "../shared/linkClick";

/** `two-pane` ships: the folder tree beside the list (the tree drops below 480 px and the
 * breadcrumb takes its place). `breadcrumb` and `compact` are gallery alternatives. */
export type BookmarksLayout = "two-pane" | "breadcrumb" | "compact";

/** Every row is this tall, so the list virtualizes on fixed offsets and nothing reflows. */
const ROW_HEIGHT: Record<BookmarksLayout, number> = { "two-pane": 28, breadcrumb: 28, compact: 24 };
const DRAG_TYPE = "application/x-cmux-bookmarks";

type OpenMenu = { session: number; x: number; y: number; items: PageMenuItem[]; returnFocus: HTMLElement | null };
type DropMark = { id: string; kind: "before" | "into" } | null;

// A stable callback ref: React calls it only when the node mounts.
const focusOnMount = (node: HTMLInputElement | null) => node?.focus();

/** A plain key: no Cmd, Ctrl or Option (those belong to the app's key dispatcher). */
function plain(event: KeyboardEvent): boolean {
  if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return false;
  return !event.metaKey && !event.ctrlKey && !event.altKey;
}

export function BookmarksPage({
  store,
  strings,
  layout = "two-pane",
}: {
  store: BookmarksStore;
  strings: Strings;
  layout?: BookmarksLayout;
}) {
  const snap = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const [menu, setMenu] = useState<OpenMenu | null>(null);
  const [dropMark, setDropMark] = useState<DropMark>(null);
  // Even when two native menus open before the first reply, each owns its own actions.
  const menuSession = useRef(0);
  const dragged = useRef<string[]>([]);
  const { t, format } = strings;
  // The host's root titles, else the page's own (a host that has not answered yet).
  const titles: RootTitles = {
    bar: snap.titles.bar || t("root.bar"),
    other: snap.titles.other || t("root.other"),
  };
  // A lost host keeps the rows it had and says so only once it lasts (a launch, a daemon restart: the
  // store re-reads once the link is back), as a corner mark that takes no room.
  const down = snap.connection === "disconnected";
  const downLasting = useConnectionQuiet(down);
  const searching = snap.results !== null;
  const rows = snap.rows;
  // Built once per list, so a focus or selection change looks a row up instead of scanning the rows.
  const indexOf = useMemo(() => {
    const map = new Map<string, number>();
    for (let i = 0; i < rows.length; i += 1) map.set(rows[i]!.id, i);
    return map;
  }, [rows]);
  const selected = useMemo(() => new Set(snap.selection), [snap.selection]);
  const focusIndex = snap.focus === undefined ? -1 : (indexOf.get(snap.focus) ?? -1);

  const openMenu = (event: MouseEvent, items: PageMenuItem[]) => {
    const doc = event.currentTarget instanceof HTMLElement ? event.currentTarget.ownerDocument : document;
    if (isPageHidden(doc)) return;
    event.preventDefault();
    event.stopPropagation();
    setMenu({
      session: ++menuSession.current,
      x: event.clientX,
      y: event.clientY,
      items,
      returnFocus: event.currentTarget instanceof HTMLElement ? event.currentTarget : null,
    });
  };

  const addItems = (): PageMenuItem[] => [
    { id: "addBookmark", label: t("verb.addBookmark"), run: () => store.startAddBookmark() },
    { id: "addFolder", label: t("verb.addFolder"), run: () => store.startAddFolder() },
  ];

  const moreItems = (): PageMenuItem[] => [
    ...addItems(),
    { id: "import", label: t("verb.import"), separatorBefore: true, run: () => void store.importFile() },
    { id: "importFromBrowser", label: t("verb.importFromBrowser"), run: () => void store.importFromBrowser() },
    { id: "export", label: t("verb.export"), separatorBefore: true, run: () => void store.exportFile() },
  ];

  const nodeItems = (node: Bookmark, selection: readonly string[]): PageMenuItem[] => {
    const remove: PageMenuItem = {
      id: "delete",
      label: t("verb.delete"),
      destructive: true,
      separatorBefore: true,
      run: () => void store.deleteSelection(selection),
    };
    if (selection.length > 1) return [{ ...remove, separatorBefore: false }];
    const items: PageMenuItem[] = [];
    if (node.kind === "folder") {
      const count = urlCount(snap.tree, node.id);
      items.push(
        {
          id: "openAll",
          label: format("verb.openAll", String(count)),
          disabled: count === 0,
          run: () => void store.openAll(node),
        },
        { id: "rename", label: t("verb.rename"), run: () => store.startEdit(node) },
      );
      if (snap.canSetFolderIcons) {
        items.push({ id: "setIcon", label: t("verb.setIcon"), run: () => void store.setIcon(node) });
        if (node.icon)
          items.push({ id: "removeIcon", label: t("verb.removeIcon"), run: () => void store.clearIcon(node) });
      }
    } else {
      items.push(
        { id: "open", label: t("verb.open"), run: () => void store.open(node, "current") },
        { id: "openInNewTab", label: t("verb.openInNewTab"), run: () => void store.open(node, "newTab") },
        {
          id: "openInBackgroundTab",
          label: t("verb.openInBackgroundTab"),
          run: () => void store.open(node, "backgroundTab"),
        },
        { id: "edit", label: t("verb.edit"), separatorBefore: true, run: () => store.startEdit(node) },
      );
      if (node.url) items.push({ id: "copyURL", label: t("verb.copyURL"), run: () => void store.copyURL(node) });
    }
    if (searching) items.push({ id: "showInFolder", label: t("verb.showInFolder"), run: () => store.reveal(node.id) });
    items.push(remove);
    return items;
  };

  const rowMenu = (node: Bookmark, event: MouseEvent) => {
    // A right-click outside the selection selects that row alone, as Finder and the Swift list do.
    const selection = snap.selection.includes(node.id) ? snap.selection : [node.id];
    if (selection !== snap.selection) store.select(node.id);
    openMenu(event, nodeItems(node, selection));
  };

  // Up and Down on a row take DOM focus to the row they select (CMUX-303): the rows rove one tabindex,
  // and the old row may leave the virtual list, which dropped focus to the page. From the search
  // field focus stays in the field.
  const pane = useRef<HTMLDivElement | null>(null);
  const focusFollows = useRef(false);
  useLayoutEffect(() => {
    if (!focusFollows.current) return;
    focusFollows.current = false;
    const row = [...(pane.current?.querySelectorAll<HTMLElement>(".bm-row") ?? [])].find(
      (element) => element.dataset.bookmark === snap.focus,
    );
    row?.focus();
  }, [snap.focus]);

  const listKeys = (event: KeyboardEvent, allowShiftRange = true) => {
    if (!plain(event)) return;
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      if (event.shiftKey && !allowShiftRange) return;
      const next = moveSelection(rows, snap.focus, event.key === "ArrowDown" ? 1 : -1);
      const fromRow = event.target instanceof Element && event.target.closest(".bm-row") !== null;
      focusFollows.current = fromRow && next !== undefined && next !== snap.focus;
      store.select(next, event.shiftKey ? "range" : "single");
    } else if (event.key === "Enter") {
      if (event.shiftKey) return;
      const node = focusIndex >= 0 ? rows[focusIndex] : undefined;
      if (!node) return;
      store.activate(node);
    } else return;
    event.preventDefault();
  };

  // Delete and Backspace remove the selection only from the list itself: in the field they edit text.
  const listOnlyKeys = (event: KeyboardEvent) => {
    if (
      plain(event) &&
      !event.shiftKey &&
      (event.key === "Delete" || event.key === "Backspace") &&
      snap.selection.length > 0
    ) {
      event.preventDefault();
      void store.deleteSelection();
      return;
    }
    listKeys(event, true);
  };

  const searchKeys = (event: KeyboardEvent<HTMLInputElement>) => {
    if (plain(event) && !event.shiftKey && event.key === "Escape" && snap.text) {
      store.setText("");
      event.preventDefault();
      return;
    }
    listKeys(event, false);
  };

  // Drag: a row of the selection carries the whole selection; any other row carries itself.
  const dragStart = (node: Bookmark, event: DragEvent) => {
    const ids = snap.selection.includes(node.id) ? [...snap.selection] : [node.id];
    if (!snap.selection.includes(node.id)) store.select(node.id);
    dragged.current = ids;
    event.dataTransfer.effectAllowed = "move";
    event.dataTransfer.setData(DRAG_TYPE, JSON.stringify(ids));
    if (node.url) event.dataTransfer.setData("text/uri-list", node.url);
  };
  const markDrop = (id: string, kind: "into" | "before") => {
    setDropMark({ id, kind });
  };
  const dragEnd = useCallback(() => {
    dragged.current = [];
    setDropMark(null);
  }, []);
  const overRow = (node: Bookmark, event: DragEvent) => {
    const place = dropOnRow(snap.tree, dragged.current, node);
    if (!place) return;
    event.preventDefault();
    event.dataTransfer.dropEffect = "move";
    const kind = place.parent === node.id ? "into" : "before";
    if (dropMark?.id !== node.id || dropMark.kind !== kind) markDrop(node.id, kind);
  };
  const dropRow = (node: Bookmark, event: DragEvent) => {
    event.preventDefault();
    const ids = dragged.current;
    dragEnd();
    void store.dropOnRow(ids, node);
  };

  // The rows' handlers: one object for the page's life, each taking the row's node, so a row (a memo
  // boundary) keeps its props when the page re-renders. They read this render's snapshot and drop
  // mark through `latest`, set after each commit (events come after it).
  const latest = useRef({ dropMark, rowMenu, dragStart, overRow, dropRow });
  useLayoutEffect(() => {
    latest.current = { dropMark, rowMenu, dragStart, overRow, dropRow };
  });
  const rowEvents = useMemo<RowEvents>(
    () => ({
      click: (node, event) => {
        event.currentTarget.focus();
        store.select(node.id, event.shiftKey ? "range" : event.metaKey ? "toggle" : "single");
      },
      open: (node) => store.activate(node),
      // A middle click, or a Cmd-double-click, opens a bookmark in a new tab (Cmd-click stays a selection).
      openClick: (node, event) => {
        if (node.kind !== "folder") void store.open(node, "click", linkClick(event));
      },
      menu: (node, event) => latest.current.rowMenu(node, event),
      dragStart: (node, event) => latest.current.dragStart(node, event),
      dragEnd,
      dragOver: (node, event) => latest.current.overRow(node, event),
      dragLeave: (node) => {
        if (latest.current.dropMark?.id === node.id) setDropMark(null);
      },
      drop: (node, event) => latest.current.dropRow(node, event),
    }),
    [store, dragEnd],
  );
  const overFolder = (folder: string, event: DragEvent) => {
    if (!dropInto(snap.tree, dragged.current, folder)) return;
    event.preventDefault();
    event.dataTransfer.dropEffect = "move";
    if (dropMark?.id !== folder || dropMark.kind !== "into") markDrop(folder, "into");
  };
  const dropFolder = (folder: string, event: DragEvent) => {
    event.preventDefault();
    const ids = dragged.current;
    dragEnd();
    void store.dropInto(ids, folder);
  };

  // Icons are asked for by the rows the list draws, in one call per commit. A scroll re-renders only
  // the virtual list, never this page, so an effect here missed the rows it brought in (CMUX-300).
  const wantedIcons = useRef<Bookmark[]>([]);
  const askIcon = useCallback(
    (node: Bookmark) => {
      if (wantedIcons.current.push(node) > 1) return;
      queueMicrotask(() => {
        const nodes = wantedIcons.current;
        wantedIcons.current = [];
        void store.requestIcons(nodes);
      });
    },
    [store],
  );

  // The tree's handlers keep their identity across the page's renders (each calls this render's),
  // so a search keystroke, which changes only the list, does not draw the tree (a memo boundary).
  const treeOn = useStableHandlers<TreeHandlers>({
    onShow: (folder) => store.showFolder(folder),
    onToggle: (folder, open) => store.setCollapsed(folder, !open),
    onMenu: (node, event) => openMenu(event, nodeItems(node, [node.id])),
    onDragOver: overFolder,
    onDragLeave: (folder) => {
      if (dropMark?.id === folder) setDropMark(null);
    },
    onDrop: dropFolder,
  });

  const trail = folderTrail(snap.tree, snap.folder, titles);
  // Without the tree (narrow, or the breadcrumb layout) the path starts at one root: the other is
  // one click away here.
  const shownRoot = trail[0]?.id;
  const roots = (
    <fieldset className={`bm-roots${layout === "two-pane" ? " is-narrow-only" : ""}`} aria-label={t("page.title")}>
      {(["bar", "other"] as const).map((root) => (
        <button
          key={root}
          type="button"
          className="bm-root"
          aria-pressed={shownRoot === root}
          onClick={() => store.showFolder(root)}
        >
          {titles[root]}
        </button>
      ))}
    </fieldset>
  );
  const crumbs = (
    <Breadcrumbs
      className={`bm-crumbs${layout === "two-pane" ? " is-narrow-only" : ""}`}
      crumbClassName="bm-crumb"
      label={t("page.title")}
      crumbs={trail.map((step) => ({ label: step.title, path: step.id }))}
      separator={() => (
        <span className="bm-crumb-separator" aria-hidden="true">
          ›
        </span>
      )}
      onNavigate={(crumb) => store.showFolder(crumb.path)}
    />
  );

  const empty = rows.length === 0;
  const list = (
    // The list pane takes the plain keys of its rows; the search field forwards Up, Down and Return.
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions, jsx-a11y/click-events-have-key-events -- the rows are the grid's; this only hears their keys and the empty area's menu and click.
    <div
      ref={pane}
      className="bm-list-pane"
      onKeyDown={listOnlyKeys}
      onContextMenu={(event) => openMenu(event, addItems())}
      onClick={(event) => {
        // A click on no row (below the last one) clears the selection.
        if (event.target instanceof Element && !event.target.closest(".bm-row")) store.select(undefined);
      }}
    >
      {layout === "two-pane" ? roots : null}
      {layout === "two-pane" ? crumbs : null}
      {snap.notice && !down ? (
        <p className="bm-notice" role="alert">
          {snap.notice.message}
        </p>
      ) : null}
      {downLasting ? <ConnectionChip text={t("page.disconnected")} /> : null}
      {empty ? (
        snap.loading || down ? null : (
          <div className="bm-empty">
            <span className="bm-empty-title">{t(searching ? "page.emptySearchTitle" : "page.emptyTitle")}</span>
            {searching ? null : <span className="bm-empty-hint">{t("page.emptyHint")}</span>}
          </div>
        )
      ) : (
        <VirtualList
          id="bm-list"
          className="bm-list"
          role="grid"
          label={searching ? t("page.search") : (trail.at(-1)?.title ?? t("page.title"))}
          count={rows.length}
          estimateSize={() => ROW_HEIGHT[layout]}
          activeIndex={focusIndex >= 0 ? focusIndex : undefined}
          activeScrollKey={`${snap.folder}\0${snap.text}\0${snap.focus ?? ""}`}
          renderRow={(index, style) => {
            const node = rows[index];
            if (!node) return null;
            return (
              <BookmarkRow
                key={node.id}
                node={node}
                style={style}
                index={index}
                layout={layout}
                selected={selected.has(node.id)}
                focused={node.id === snap.focus}
                drop={dropMark?.id === node.id ? dropMark.kind : undefined}
                detail={
                  searching
                    ? folderPath(snap.tree, node.id, titles).join(PATH_SEPARATOR)
                    : node.url && layout !== "compact"
                      ? displayURL(node.url)
                      : ""
                }
                icon={snap.icons[iconKey(node)]}
                onShown={askIcon}
                on={rowEvents}
              />
            );
          }}
        />
      )}
    </div>
  );

  return (
    <div className={`bm-page is-${layout}`}>
      <header className="bm-header">
        <h1 className="bm-title">{t("page.title")}</h1>
        <input
          className="bm-search"
          type="search"
          placeholder={t("page.search")}
          aria-label={t("page.search")}
          aria-controls="bm-list"
          value={snap.text}
          disabled={downLasting}
          ref={focusOnMount}
          onChange={(event) => store.setText(event.target.value)}
          onKeyDown={searchKeys}
        />
        <button
          type="button"
          className="bm-more"
          aria-label={t("page.more")}
          title={t("page.more")}
          onClick={(event) => {
            if (isPageHidden(event.currentTarget.ownerDocument)) return;
            const rect = event.currentTarget.getBoundingClientRect();
            setMenu({
              session: ++menuSession.current,
              x: rect.left,
              y: rect.bottom + 4,
              items: moreItems(),
              returnFocus: event.currentTarget,
            });
          }}
        >
          <MoreGlyph />
        </button>
      </header>
      {layout === "two-pane" ? null : roots}
      {layout === "two-pane" ? null : crumbs}
      <div className="bm-body">
        {layout === "two-pane" ? (
          <FolderTree
            tree={snap.tree}
            collapsed={snap.collapsed}
            selected={searching ? undefined : snap.folder}
            bar={titles.bar}
            other={titles.other}
            dropMark={dropMark}
            label={t("page.title")}
            {...treeOn}
          />
        ) : null}
        {list}
      </div>
      {snap.editor ? (
        <BookmarkEditor store={store} editor={snap.editor} tree={snap.tree} titles={titles} strings={strings} />
      ) : null}
      {menu && (
        <PageMenu
          key={menu.session}
          x={menu.x}
          y={menu.y}
          items={menu.items}
          returnFocus={menu.returnFocus}
          onClose={() => setMenu(null)}
        />
      )}
    </div>
  );
}

interface RowProps {
  node: Bookmark;
  style: React.CSSProperties;
  index: number;
  layout: BookmarksLayout;
  selected: boolean;
  focused: boolean;
  drop?: "before" | "into";
  detail: string;
  icon?: RowIcon | null;
  /** The row is drawn without an icon asked for yet (undefined, not null: null is "the host has none"). */
  onShown: (node: Bookmark) => void;
  on: RowEvents;
}

/** A row's handlers, shared by every row: each takes the row's node. */
interface RowEvents {
  click: (node: Bookmark, event: MouseEvent<HTMLDivElement>) => void;
  open: (node: Bookmark) => void;
  openClick: (node: Bookmark, event: MouseEvent<HTMLDivElement>) => void;
  menu: (node: Bookmark, event: MouseEvent) => void;
  dragStart: (node: Bookmark, event: DragEvent) => void;
  dragEnd: () => void;
  dragOver: (node: Bookmark, event: DragEvent) => void;
  dragLeave: (node: Bookmark) => void;
  drop: (node: Bookmark, event: DragEvent) => void;
}

const BookmarkRow = memo(function BookmarkRow({
  node,
  style,
  index,
  layout,
  selected,
  focused,
  drop,
  detail,
  icon,
  onShown,
  on,
}: RowProps) {
  const title = node.title || (node.url ? displayURL(node.url) : "");
  const unasked = icon === undefined;
  useEffect(() => {
    if (unasked) onShown(node);
  }, [node, unasked, onShown]);
  // A compact row shows no address: its hover card does. Any other layout's rows have no card, so
  // they skip the card's hooks (a search's first letter mounts a screenful of rows at once). The
  // layout is the page's for its life, so a row keeps one shape.
  const row = (facts: Partial<FactsTrigger>) => (
    // oxlint-disable-next-line jsx-a11y/click-events-have-key-events -- the pane above handles the row's keys.
    <div
      {...facts}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a virtualized grid row: absolutely placed, no table layout.
      role="row"
      tabIndex={focused ? 0 : -1}
      aria-selected={selected}
      aria-rowindex={index + 1}
      data-bookmark={node.id}
      className={`bm-row${selected ? " selected" : ""}${drop ? ` drop-${drop}` : ""}`}
      style={style}
      draggable
      onClick={(event) => on.click(node, event)}
      onDoubleClick={(event) => (event.metaKey ? on.openClick(node, event) : on.open(node))}
      onAuxClick={(event) => {
        if (event.button === 1) on.openClick(node, event);
      }}
      onMouseDown={(event) => {
        if (event.button === 1) event.preventDefault(); // no autoscroll on a middle click
      }}
      onContextMenu={(event) => on.menu(node, event)}
      onDragStart={(event) => on.dragStart(node, event)}
      onDragEnd={on.dragEnd}
      onDragOver={(event) => on.dragOver(node, event)}
      onDragLeave={() => on.dragLeave(node)}
      onDrop={(event) => on.drop(node, event)}
    >
      {/* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- the one cell of a virtualized grid row. */}
      <span className="bm-row-cell" role="gridcell">
        <BookmarkIcon node={node} icon={icon} />
        <span className="bm-row-title">{title}</span>
        {detail ? <span className="bm-row-detail">{detail}</span> : null}
      </span>
    </div>
  );
  // A row of the multi-select grid: the grid pane takes its keys (Up/Down, Return, Delete).
  return layout === "compact" ? <WithFacts facts={[{ value: node.url ?? "", code: true }]}>{row}</WithFacts> : row({});
});

interface TreeHandlers {
  onShow: (folder: string) => void;
  onToggle: (folder: string, open: boolean) => void;
  onMenu: (node: Bookmark, event: MouseEvent) => void;
  onDragOver: (folder: string, event: DragEvent) => void;
  onDragLeave: (folder: string) => void;
  onDrop: (folder: string, event: DragEvent) => void;
}

interface TreeProps extends TreeHandlers {
  tree: BookmarksSnapshot["tree"];
  collapsed: BookmarksSnapshot["collapsed"];
  /** The folder the list shows; none while searching. */
  selected: string | undefined;
  bar: string;
  other: string;
  dropMark: DropMark;
  label: string;
}

/** The left folder tree (ui/Tree): the two roots and their folders, indented, each a drop target.
 * Its lines change with the folders and which are open; the drop mark reaches only the cells it
 * leaves and enters (`DropInto`), so a drag over the tree draws two cells, not every line. */
const FolderTree = memo(function FolderTree({
  tree,
  collapsed,
  selected,
  bar,
  other,
  dropMark,
  label,
  ...handlers
}: TreeProps) {
  const on = useStableHandlers({
    ...handlers,
    // A cell names its folder; the menu reads the folder's node as the tree has it now.
    onCellMenu: (id: string, event: MouseEvent) => {
      const node = tree.nodes.get(id);
      if (node) handlers.onMenu(node, event);
    },
  });
  // Each of these is one function for the tree's life, so the cells built with them stay as built.
  const { onCellMenu, onDragOver, onDragLeave, onDrop } = on;
  const cellOn = useMemo(
    () => ({ onCellMenu, onDragOver, onDragLeave, onDrop }),
    [onCellMenu, onDragOver, onDragLeave, onDrop],
  );
  const [drop] = useState(() => new DropInto());
  const dropId = dropMark?.id;
  useLayoutEffect(() => drop.set(dropId), [drop, dropId]);
  const cache = useTreeLineCache();
  const lines = useMemo(
    () =>
      cache.build((line) =>
        treeRows(tree, { bar, other }, collapsed).map((row) => {
          const expandable = hasSubfolders(tree, row.id);
          const expanded = expandable && !collapsed.has(row.id);
          return line.item(
            { key: row.id, depth: row.depth, text: row.title, expandable, expanded },
            [drop, cellOn],
            () => (
              <FolderCell
                id={row.id}
                title={row.title}
                expandable={expandable}
                expanded={expanded}
                drop={drop}
                on={cellOn}
              />
            ),
          );
        }),
      ),
    [cache, tree, collapsed, bar, other, drop, cellOn],
  );
  return (
    <nav className="bm-tree-pane" aria-label={label}>
      <Tree
        lines={lines}
        selected={selected}
        label={label}
        autoFocus={false}
        className="bm-tree"
        rowClassName="bm-tree-row"
        rowStyle={(item) => ({ paddingInlineStart: 4 + item.depth * 16 })}
        onSelect={on.onShow}
        onExpand={on.onToggle}
        onActivate={(item) => on.onShow(item.key)}
      />
      {/* Its line is the split's divider and drags as one (ui/SplitEdge.tsx). */}
      <SplitEdge
        side="end"
        property="--bookmarks-tree-width"
        storageKey="cmux.bookmarks.tree.width"
        min={140}
        max={420}
      />
    </nav>
  );
});

/** Which folder of the tree a drag would drop into: each cell reads whether it is that one. */
class DropInto {
  id: string | undefined;
  private listeners = new Set<() => void>();
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };
  set(id: string | undefined) {
    if (id === this.id) return;
    this.id = id;
    for (const listener of this.listeners) listener();
  }
}

interface CellHandlers {
  onCellMenu: (id: string, event: MouseEvent) => void;
  onDragOver: (folder: string, event: DragEvent) => void;
  onDragLeave: (folder: string) => void;
  onDrop: (folder: string, event: DragEvent) => void;
}

function FolderCell({
  id,
  title,
  expandable,
  expanded,
  drop,
  on,
}: {
  id: string;
  title: string;
  expandable: boolean;
  expanded: boolean;
  drop: DropInto;
  on: CellHandlers;
}) {
  const into = useSyncExternalStore(drop.subscribe, () => drop.id === id);
  return (
    // The drop target and the menu of the row: the tree above owns its focus and keys.
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- pointer-only drop target inside a treeitem.
    <span
      className={`bm-tree-cell${into ? " drop-into" : ""}`}
      onContextMenu={(event) => on.onCellMenu(id, event)}
      onDragOver={(event) => on.onDragOver(id, event)}
      onDragLeave={() => on.onDragLeave(id)}
      onDrop={(event) => on.onDrop(id, event)}
    >
      <span className={`bm-chevron${expandable ? "" : " is-leaf"}${expanded ? " is-open" : ""}`}>
        <ChevronGlyph />
      </span>
      <span className="bm-icon" aria-hidden="true">
        {isRoot(id) ? <BarGlyph root={id} /> : <FolderGlyph />}
      </span>
      <span className="bm-tree-title">{title}</span>
    </span>
  );
}

/** A row's icon in a box the size of a favicon, reserved before the icon arrives (no pop-in shift). */
function BookmarkIcon({ node, icon }: { node: Bookmark; icon?: RowIcon | null }) {
  return (
    <span className="bm-icon" aria-hidden="true">
      {icon?.mask ? (
        <span className="bm-icon-mask" style={{ maskImage: `url("${icon.src}")` }} />
      ) : icon ? (
        <img src={icon.src} alt="" />
      ) : node.kind === "folder" ? (
        <FolderGlyph />
      ) : (
        <GlobeGlyph />
      )}
    </span>
  );
}

function BarGlyph({ root }: { root: string }) {
  return root === "bar" ? (
    <svg viewBox="0 0 16 16" width="16" height="16">
      <path
        d="M8 2.2l1.7 3.5 3.8.55-2.75 2.68.65 3.8L8 10.95l-3.4 1.78.65-3.8L2.5 6.25l3.8-.55z"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.1"
        strokeLinejoin="round"
      />
    </svg>
  ) : (
    <FolderGlyph />
  );
}

function ChevronGlyph() {
  return (
    <svg viewBox="0 0 12 12" width="12" height="12" aria-hidden="true">
      <path d="M4.5 3l3 3-3 3" fill="none" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" />
    </svg>
  );
}

function MoreGlyph() {
  return (
    <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
      <g fill="currentColor">
        <circle cx="8" cy="3.5" r="1.3" />
        <circle cx="8" cy="8" r="1.3" />
        <circle cx="8" cy="12.5" r="1.3" />
      </g>
    </svg>
  );
}
