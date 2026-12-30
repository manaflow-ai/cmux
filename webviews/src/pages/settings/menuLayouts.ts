// Settings > Menus: the edits the page makes to a right-click menu's arrangement (Swift
// `ContextMenuLayout`): the whole menu as a tree, so any row goes anywhere at any depth. A node is a
// row key, `-` for a separator, or a submenu `{key, title?, items}`: the app's (`folder:<name>`) or
// the person's (`group:<id>`, with a title). The app sends the tree normalized (every row once,
// hidden rows kept in place), so these edits keep that shape and the page saves the whole tree.
import type { ContextMenuState, MenuLayout, MenuNode } from "./ops";

export const SEPARATOR = "-";
export const MORE = "folder:more";
export const GROUP_PREFIX = "group:";

/** A node's place: its index in each container from the top level down. */
export type Path = number[];

export type Folder = Extract<MenuNode, object>;

export const isFolder = (node: MenuNode): node is Folder => typeof node === "object";
export const keyOf = (node: MenuNode): string => (isFolder(node) ? node.key : node);
export const isGroup = (key: string) => key.startsWith(GROUP_PREFIX);

/** One row the editor draws: the node, where it is, how deep, and whether the menu hides it. */
export type VisibleRow = { node: MenuNode; path: Path; depth: number; hidden: boolean; parentHidden: boolean };

/** The rows the editor shows, top to bottom: every node, and the rows of each open submenu. */
export function visibleRows(layout: MenuLayout, open: ReadonlySet<string>): VisibleRow[] {
  const hidden = layout.hidden.length > 0 ? new Set(layout.hidden) : undefined;
  const rows: VisibleRow[] = [];
  const walk = (nodes: MenuNode[], prefix: Path, parentHidden: boolean) => {
    const depth = prefix.length;
    for (let index = 0; index < nodes.length; index += 1) {
      const node = nodes[index]!;
      const path = depth === 0 ? [index] : [...prefix, index];
      const isHidden = hidden !== undefined && hidden.has(keyOf(node));
      rows.push({ node, path, depth, hidden: isHidden, parentHidden });
      if (isFolder(node) && open.has(node.key)) walk(node.items, path, parentHidden || isHidden);
    }
  };
  walk(layout.items, [], false);
  return rows;
}

/** The node at `path`, or undefined. */
export function nodeAt(items: MenuNode[], path: Path, length = path.length): MenuNode | undefined {
  let nodes: MenuNode[] | undefined = items;
  let node: MenuNode | undefined;
  for (let i = 0; i < length; i += 1) {
    if (!nodes) return undefined;
    node = nodes[path[i]!];
    if (node === undefined) return undefined;
    nodes = isFolder(node) ? node.items : undefined;
  }
  return node;
}

/** A deep copy of `items`, so an edit never changes the tree React drew. */
function copy(items: MenuNode[]): MenuNode[] {
  const out: MenuNode[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const node = items[i]!;
    out.push(isFolder(node) ? { ...node, items: copy(node.items) } : node);
  }
  return out;
}

/** The container (a node list) at `parent` in `items`: the top level for `[]`. */
function container(items: MenuNode[], parent: Path, length = parent.length): MenuNode[] | undefined {
  if (length === 0) return items;
  const node = nodeAt(items, parent, length);
  return node && isFolder(node) ? node.items : undefined;
}

export function samePath(a: Path, b: Path): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/** Whether `path` is `ancestor` or inside it. */
export function within(path: Path, ancestor: Path): boolean {
  if (ancestor.length > path.length) return false;
  for (let i = 0; i < ancestor.length; i += 1) {
    if (path[i] !== ancestor[i]) return false;
  }
  return true;
}

/**
 * Moves the node at `from` to index `index` of the container at `parent`, as counted before the
 * move (the node's old place still counts). A submenu never goes into itself.
 */
export function move(layout: MenuLayout, from: Path, parent: Path, index: number): MenuLayout {
  if (from.length === 0 || within(parent, from)) return layout;
  const parentLen = from.length - 1;
  const at = from[parentLen]!;
  const origSource = container(layout.items, from, parentLen);
  const origTarget = container(layout.items, parent);
  if (!origSource || !origTarget || origSource[at] === undefined) return layout;
  const clamped = Math.max(0, Math.min(index, origTarget.length));
  if (origSource === origTarget && (clamped === at || clamped === at + 1)) return layout;
  const items = copy(layout.items);
  const source = container(items, from, parentLen)!;
  const target = container(items, parent)!;
  const [node] = source.splice(at, 1);
  const insertAt = source === target && clamped > at ? clamped - 1 : clamped;
  target.splice(insertAt, 0, node!);
  return { ...layout, items };
}

/** Moves the node at `path` one place up or down inside its submenu. */
export function step(layout: MenuLayout, path: Path, by: -1 | 1): MenuLayout {
  if (path.length === 0) return layout;
  const parentLen = path.length - 1;
  const at = path[parentLen]!;
  const siblings = container(layout.items, path, parentLen);
  if (!siblings || at + by < 0 || at + by >= siblings.length) return layout;
  return move(layout, path, path.slice(0, parentLen), by > 0 ? at + 2 : at - 1);
}

/** Moves the node at `path` to the end of the submenu at `parent` (`[]`: the top level). */
export function moveInto(layout: MenuLayout, path: Path, parent: Path): MenuLayout {
  const target = container(layout.items, parent);
  return target ? move(layout, path, parent, target.length) : layout;
}

/** Hides or shows `key` where it is (a hidden submenu hides what it holds). */
export function toggleHidden(layout: MenuLayout, key: string): MenuLayout {
  const idx = layout.hidden.indexOf(key);
  if (idx < 0) return { ...layout, hidden: [...layout.hidden, key] };
  const hidden: string[] = [];
  for (let i = 0; i < layout.hidden.length; i += 1) {
    const item = layout.hidden[i]!;
    if (item !== key) hidden.push(item);
  }
  return { ...layout, hidden };
}

/** Adds a separator at the end of the top level. */
export function addSeparator(layout: MenuLayout): MenuLayout {
  const items = copy(layout.items);
  items.push(SEPARATOR);
  return { ...layout, items };
}

/** Takes out the node at `path` when it is a separator. */
export function removeSeparator(layout: MenuLayout, path: Path): MenuLayout {
  if (path.length === 0 || nodeAt(layout.items, path) !== SEPARATOR) return layout;
  const items = copy(layout.items);
  container(items, path, path.length - 1)!.splice(path[path.length - 1]!, 1);
  return { ...layout, items };
}

/** A new submenu of the person's, `title`, at the end of the top level, and its key. */
export function addGroup(layout: MenuLayout, title: string, id: string): { layout: MenuLayout; key: string } {
  const key = `${GROUP_PREFIX}${id}`;
  const items = copy(layout.items);
  items.push({ key, title, items: [] });
  return { layout: { ...layout, items }, key };
}

/** Renames the person's submenu at `path`. */
export function renameGroup(layout: MenuLayout, path: Path, title: string): MenuLayout {
  const existing = nodeAt(layout.items, path);
  if (!existing || !isFolder(existing) || !isGroup(existing.key)) return layout;
  const items = copy(layout.items);
  const node = nodeAt(items, path) as Folder;
  node.title = title;
  return { ...layout, items };
}

/** Deletes the person's submenu at `path`; what it held takes its place. */
export function deleteGroup(layout: MenuLayout, path: Path): MenuLayout {
  const existing = nodeAt(layout.items, path);
  if (!existing || !isFolder(existing) || !isGroup(existing.key)) return layout;
  const items = copy(layout.items);
  const node = nodeAt(items, path) as Folder;
  container(items, path, path.length - 1)!.splice(path[path.length - 1]!, 1, ...node.items);
  const hiddenIdx = layout.hidden.indexOf(node.key);
  let hidden = layout.hidden;
  if (hiddenIdx >= 0) {
    hidden = [];
    for (let i = 0; i < layout.hidden.length; i += 1) {
      const k = layout.hidden[i]!;
      if (k !== node.key) hidden.push(k);
    }
  }
  return { ...layout, hidden, items };
}

/** A submenu a node can move into: its path and the titles that lead to it. */
export type Destination = { path: Path; trail: string[] };

/**
 * Every submenu the node at `path` can move into, in menu order, the top level first; a submenu
 * never into itself or one inside it.
 */
export function destinations(layout: MenuLayout, path: Path, title: (node: Folder) => string): Destination[] {
  const result: Destination[] = [{ path: [], trail: [] }];
  const walk = (nodes: MenuNode[], prefix: Path, trail: string[]) => {
    for (let index = 0; index < nodes.length; index += 1) {
      const node = nodes[index]!;
      if (!isFolder(node)) continue;
      const at = prefix.length === 0 ? [index] : [...prefix, index];
      if (within(at, path)) continue;
      const names = trail.length === 0 ? [title(node)] : [...trail, title(node)];
      result.push({ path: at, trail: names });
      walk(node.items, at, names);
    }
  };
  walk(layout.items, [], []);
  return result;
}

function equal(a: MenuNode[], b: MenuNode[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let index = 0; index < a.length; index += 1) {
    const node = a[index]!;
    const other = b[index]!;
    if (!isFolder(node) || !isFolder(other)) {
      if (node !== other) return false;
      continue;
    }
    if (node.key !== other.key || (node.title ?? null) !== (other.title ?? null) || !equal(node.items, other.items)) {
      return false;
    }
  }
  return true;
}

/** Whether two layouts arrange the menu the same way (the host re-sends equal layouts as new objects). */
export function sameLayout(a: MenuLayout, b: MenuLayout): boolean {
  if (a === b) return true;
  if (a.hidden.length !== b.hidden.length) return false;
  for (let i = 0; i < a.hidden.length; i += 1) {
    if (a.hidden[i] !== b.hidden[i]) return false;
  }
  return equal(a.items, b.items);
}

/** Whether `layout` is the app's own arrangement (Reset has nothing to do). */
export function isGenerated(menu: ContextMenuState, layout: MenuLayout): boolean {
  return layout.hidden.length === 0 && equal(layout.items, menu.generated.items);
}
