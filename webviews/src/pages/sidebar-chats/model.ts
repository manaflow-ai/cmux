// The sidebar's chat history blocks (cmux-page://cmux.sidebar-chats/): what one block draws and the
// ops it sends its native host (SidebarChatHistoryPage.swift, CmuxNextSidebar). The sidebar lists two
// blocks when the session tree is on, Pinned above the workspaces and Earlier under them; each is its
// own page in the list's gap for it. The host owns the data, the heights and every action: it streams
// one block per change, and a click goes back as a call the host checks against the person's own
// gesture and the rows it sent. The page only draws and reports.

export const SidebarChatsOps = {
  /** Stream: the block to draw, with a new `revision` on every change. */
  block: "cmux.sidebarChats.block",
  /** {revision, chat}: a row was clicked; the host opens (resumes) the chat. */
  open: "cmux.sidebarChats.open",
  /** {revision}: Earlier's header was clicked; the host folds or unfolds Earlier. */
  fold: "cmux.sidebarChats.fold",
  /** {revision}: Show More was clicked; the host lists the next page. */
  more: "cmux.sidebarChats.more",
  /** {revision, chat, point: {x, y}}: a row's right click; the host shows its Pin or Unpin menu at `point`. */
  menu: "cmux.sidebarChats.menu",
  /** {revision, height}: `revision` is drawn and is `height` CSS px tall (the host's gap for it). */
  ready: "cmux.sidebarChats.ready",
  /** Stream, host to page: {revision, top, height} in CSS px, the part of this block's page the sidebar shows
   * (`height` 0: scrolled out). At most one per frame, after each `ready` and each block push, and at once on
   * subscribe. The page then mounts only the rows near it (`sliceRange`); before the first it draws every row.
   * The old wire: a host that streams `visibleSlice` sends none. Accepted until that host ships, then it goes. */
  slice: "cmux.sidebarChats.slice",
  /** Stream, host to page, subscribed with `{surface}` (`sliceSurface`): {surface, revision, top, height}, the same
   * slice as `slice` on the page's generic visible-slice stream. Once one arrives for a surface, `slice` events for
   * it are ignored. */
  visibleSlice: "cmux.page.visibleSlice",
} as const;

export type SidebarChatsPart = "pinned" | "earlier";

/** Where the transcript lives. `here` is omitted from the wire for compact rows. */
export type SidebarChatPlace = "here" | "cloud" | "fetching" | "elsewhere";

export const SIDEBAR_CHATS_PARTS: readonly SidebarChatsPart[] = ["pinned", "earlier"];

/** A block's surface on `cmux.page.visibleSlice` (the host's `SidebarChatHistoryHost.surface`). */
export function sliceSurface(part: SidebarChatsPart): string {
  return `sidebar-chats:${part}`;
}

/** One chat row. `meta` is its age ("12m"), formatted by the host; `markColor` is set for a harness no
 * mark knows, whose generic mark takes that stable colour. */
export interface SidebarChatRow {
  id: string;
  title: string;
  meta?: string | null;
  harness?: string | null;
  markColor?: string | null;
  place?: SidebarChatPlace;
  home?: string | null;
  progress?: number | null;
  offline?: boolean;
}

/** The sidebar's grid in CSS px (one px is one point: the page keeps the sidebar's scale). */
export interface SidebarChatsMetrics {
  /** The header's height, a row's height and the gap under each row. */
  header: number;
  row: number;
  spacing: number;
  /** A row's hover fill corner. */
  radius: number;
  /** The icon column's leading edge and box, and the mark's side in it. */
  iconX: number;
  iconBox: number;
  glyph: number;
  /** Where a row's title starts with a mark, and without one (Show More, Loading). */
  textX: number;
  plainTextX: number;
  /** Where the header's name starts. */
  headerX: number;
  /** A row's age ends this far from the right edge. */
  edge: number;
  /** The header's name ends this far from the right edge (clear of the chevron's column). */
  headerEnd: number;
  /** The chevron's right edge from the block's right edge, and its side. */
  chevronEnd: number;
  chevron: number;
  /** The title, age and header point sizes. */
  titleSize: number;
  metaSize: number;
  headerSize: number;
}

export interface SidebarChatsBlock {
  revision: number;
  part: SidebarChatsPart;
  /** Earlier is folded to its header (no rows, no Show More). */
  folded: boolean;
  rows: SidebarChatRow[];
  /** The row under the page: Show More, Loading (acpmux has not sent Earlier's rows yet), or none. */
  tail: "more" | "loading" | null;
  metrics: SidebarChatsMetrics;
}

export interface SidebarChatsStrings {
  pinned: string;
  earlier: string;
  showMore: string;
  loading: string;
  inCloud: string;
  downloading: string;
  onMachine: string;
  offline: string;
}

/** The block drawn before the host's first event: nothing (height 0). */
export const NO_BLOCK: SidebarChatsBlock | null = null;

/** Earlier folds; Pinned does not. */
export function isFoldable(block: SidebarChatsBlock): boolean {
  return block.part === "earlier";
}

/** The block's height in CSS px, as the host's layout reserves it (`SidebarChatHistoryState.pinnedHeight` and
 * `earlierHeight`): the header, then a row and its spacing for each chat and the tail. */
export function blockHeight(block: SidebarChatsBlock): number {
  const { header, row, spacing } = block.metrics;
  if (block.folded) return header;
  const rows = block.rows.length + (block.tail ? 1 : 0);
  return header + rows * (row + spacing);
}

/** A row's spoken name, including transcript placement when the host supplied it. */
export function rowLabel(row: SidebarChatRow): string {
  const place = row.place ?? "here";
  const status =
    place === "cloud"
      ? "in the cloud"
      : place === "fetching"
        ? "downloading"
        : place === "elsewhere"
          ? `on ${row.home ?? "another machine"}${row.offline ? ", offline" : ""}`
          : null;
  return [row.title, row.harness, row.meta, status].filter((part): part is string => !!part).join(", ");
}

export function rowStatus(row: SidebarChatRow, strings: SidebarChatsStrings): string | null {
  const place = row.place ?? "here";
  if (place === "cloud") return strings.inCloud;
  if (place === "fetching") return strings.downloading;
  if (place !== "elsewhere") return null;
  const machine = strings.onMachine.replace("{machine}", row.home ?? "another machine");
  return row.offline ? `${machine} · ${strings.offline}` : machine;
}

/** The visible part of the block's page, in CSS px from its top (`SidebarChatsOps.slice`). */
export interface SidebarChatsSlice {
  revision: number;
  top: number;
  height: number;
}

/** The rows a slice mounts, `[start, end)` over `block.rows`: those that meet `[top - height, top + 2 * height]`
 * (one slice height of overscan each side). Each row takes `row + spacing` under the header, as `blockHeight`
 * counts it. A slice of height 0 (scrolled out) mounts none. */
export function sliceRange(block: SidebarChatsBlock, slice: SidebarChatsSlice): { start: number; end: number } {
  const count = block.folded ? 0 : block.rows.length;
  if (slice.height <= 0 || count === 0) return { start: 0, end: 0 };
  const { header, row, spacing } = block.metrics;
  const stride = row + spacing;
  if (!(stride > 0)) return { start: 0, end: count };
  const low = slice.top - slice.height - header;
  const high = slice.top + 2 * slice.height - header;
  // Row i spans [i * stride, (i + 1) * stride); it meets [low, high] when it starts before high and ends after low.
  const start = Math.min(count, Math.max(0, Math.floor(low / stride)));
  const end = Math.min(count, Math.max(start, Math.ceil(high / stride)));
  return { start, end };
}

/** A slice event from the host, checked: anything that is not one (a missing or non-finite field, a negative
 * height) is dropped. */
export function parseSlice(data: unknown): SidebarChatsSlice | null {
  if (!data || typeof data !== "object") return null;
  const { revision, top, height } = data as Record<string, unknown>;
  const finite = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value);
  if (!finite(revision) || !finite(top) || !finite(height) || height < 0) return null;
  return { revision, top, height };
}

/** A `cmux.page.visibleSlice` event, checked: its surface (one of the blocks') and the slice; else null. */
export function parseVisibleSlice(data: unknown): { surface: string; slice: SidebarChatsSlice } | null {
  const slice = parseSlice(data);
  const surface = (data as Record<string, unknown> | null)?.surface;
  if (!slice || !SIDEBAR_CHATS_PARTS.some((part) => sliceSurface(part) === surface)) return null;
  return { surface: surface as string, slice };
}

/** A block event from the host, checked: anything that is not one is dropped. */
export function parseBlock(data: unknown): SidebarChatsBlock | null {
  if (!data || typeof data !== "object") return null;
  const value = data as Partial<SidebarChatsBlock>;
  if (typeof value.revision !== "number" || (value.part !== "pinned" && value.part !== "earlier")) return null;
  if (!Array.isArray(value.rows) || !value.metrics || typeof value.metrics !== "object") return null;
  const rows = value.rows.filter(
    (row): row is SidebarChatRow =>
      !!row &&
      typeof row === "object" &&
      typeof row.id === "string" &&
      typeof row.title === "string" &&
      (row.place === undefined || row.place === "here" || row.place === "cloud" || row.place === "fetching" || row.place === "elsewhere"),
  );
  const tail = value.tail === "more" || value.tail === "loading" ? value.tail : null;
  return { revision: value.revision, part: value.part, folded: !!value.folded, rows, tail, metrics: value.metrics };
}

/** A click the page draws before the host answers it: Earlier's fold (to `folded`) or Show More (made with
 * `rows` chats listed). `answered`: the host's call returned, so its next block is the answer. */
export type SidebarChatsPending =
  | { kind: "fold"; folded: boolean; answered: boolean }
  | { kind: "more"; rows: number; answered: boolean };

/** What Earlier last listed while open: an unfold draws these at once, until the host's block. */
export interface SidebarChatsOpenRows {
  rows: SidebarChatRow[];
  tail: SidebarChatsBlock["tail"];
}

/** The block as the page draws it while `pending` waits for the host: a fold shows only the header, an unfold
 * the rows Earlier last listed (`open`), Show More reads Loading. The host's block replaces it when it answers. */
export function drawnBlock(
  block: SidebarChatsBlock,
  pending: SidebarChatsPending | null,
  open: SidebarChatsOpenRows | null,
): SidebarChatsBlock {
  if (!pending) return block;
  if (pending.kind === "more") return block.tail === "more" ? { ...block, tail: "loading" } : block;
  if (pending.folded) return { ...block, folded: true, rows: [], tail: null };
  if (!block.folded) return block;
  return { ...block, folded: false, rows: open?.rows ?? block.rows, tail: open?.tail ?? block.tail };
}

/** Whether `next` from the host ends `pending`: it shows the fold asked for, or new rows or another tail after
 * Show More, or it is the first block after the host's call returned (the host's own answer). */
export function answers(pending: SidebarChatsPending, next: SidebarChatsBlock): boolean {
  if (pending.answered) return true;
  if (pending.kind === "fold") return next.folded === pending.folded;
  return next.rows.length !== pending.rows || next.tail !== "more";
}
