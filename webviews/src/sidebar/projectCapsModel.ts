// Pure model of the sidebar's per-project caps (Leo, 2026-11-10): each project shows its first 5
// quiet chats, then "Show N more", which opens inline 20 at a time and reads "Show less" once
// everything shows. Active chats always show and never use up the cap: pinned, the selected row,
// running, unread (blue) and waiting on you (yellow). Pinned come first, then yellow, then blue
// float to the top of the project; running and selected chats keep their place. One row over the
// cap shows whole (a row that hides one row saves nothing). This is the gallery's copy of the Rust
// rule (`cmux-layout-reducer::sidebar_caps`), with tests (projectCapsModel.test.ts).

export type ChatState = "idle" | "running" | "unread" | "waiting";

export type CapChat = Readonly<{
  id: string;
  title: string;
  /** Harness id: picks the row's icon colour (a stable per-item fallback). */
  harness: string;
  /** Faint relative age shown at rest. */
  age: string;
  state: ChatState;
  pinned?: boolean;
  selected?: boolean;
}>;

export type CapProject = Readonly<{
  id: string;
  name: string;
  /** Most recent first. */
  chats: readonly CapChat[];
}>;

/** Rows a project shows before "Show N more". */
export const RECENT_CAP = 5;
/** Rows each "Show more" adds. */
export const PAGE_SIZE = 20;
/** Rows the Needs you section shows before its "N more". */
export const NEEDS_YOU_CAP = 3;

/** A row of a project and the page it opens on (0: always shown; n: the nth "Show more"). */
export type CapRow = Readonly<{ chat: CapChat; page: number }>;

export type ProjectLayout = Readonly<{
  rows: readonly CapRow[];
  /** Pages behind "Show more"; 0 when everything fits under the cap. */
  pages: number;
  /** Rows each page adds, by page index (page 1 at [0]). */
  pageCounts: readonly number[];
}>;

/** Always shown whatever the cap, and never counted against it. */
export const isActive = (chat: CapChat) => chat.pinned === true || chat.selected === true || chat.state !== "idle";

/**
 * The project's rows in display order, each tagged with the page that reveals it. Pinned, then
 * waiting (yellow), then unread (blue) float to the top in recency order; the rest keep recency
 * order. Active rows are page 0 and leave the cap alone; quiet rows fill the 5-row cap, then pages
 * of 20, and a last page of one row joins the page before it.
 */
export function layoutProject(chats: readonly CapChat[]): ProjectLayout {
  const pinned: CapRow[] = [];
  const waiting: CapRow[] = [];
  const unread: CapRow[] = [];
  const rest: CapChat[] = [];
  let quietTotal = 0;
  for (let i = 0; i < chats.length; i += 1) {
    const chat = chats[i]!;
    if (chat.pinned) {
      pinned.push({ chat, page: 0 });
    } else if (chat.state === "waiting") {
      waiting.push({ chat, page: 0 });
    } else if (chat.state === "unread") {
      unread.push({ chat, page: 0 });
    } else {
      rest.push(chat);
      if (chat.selected !== true && chat.state === "idle") quietTotal += 1;
    }
  }
  const pageCounts: number[] = [];
  let hiddenTotal = 0;
  for (let left = quietTotal - RECENT_CAP; left > 0; left -= PAGE_SIZE) {
    const count = left < PAGE_SIZE ? left : PAGE_SIZE;
    pageCounts.push(count);
    hiddenTotal += count;
  }
  // One row over a limit shows whole: fold a last page of one into the page before it (or the cap).
  if (pageCounts.length > 0 && pageCounts[pageCounts.length - 1] === 1) {
    pageCounts.pop();
    if (pageCounts.length > 0) pageCounts[pageCounts.length - 1]! += 1;
    else hiddenTotal -= 1;
  }
  const firstPageCap = quietTotal - hiddenTotal;
  const pages = pageCounts.length;
  const rows = new Array<CapRow>(chats.length);
  let out = 0;
  for (let i = 0; i < pinned.length; i += 1) rows[out++] = pinned[i]!;
  for (let i = 0; i < waiting.length; i += 1) rows[out++] = waiting[i]!;
  for (let i = 0; i < unread.length; i += 1) rows[out++] = unread[i]!;
  let quiet = 0;
  for (let i = 0; i < rest.length; i += 1) {
    const chat = rest[i]!;
    if (chat.selected === true || chat.state !== "idle") {
      rows[out++] = { chat, page: 0 };
    } else {
      const q = quiet++;
      let page = 0;
      if (q >= firstPageCap) {
        page = Math.floor((q - firstPageCap) / PAGE_SIZE) + 1;
        if (page > pages) page = pages;
      }
      rows[out++] = { chat, page };
    }
  }
  return { rows, pages, pageCounts };
}

/**
 * What the project's last row says with `open` pages showing, or null (no row). The count is how
 * many one press reveals: 20 while 20 or more hide, else the rest.
 */
export function moreLabel(
  layout: ProjectLayout,
  open: number,
): { kind: "more"; count: number } | { kind: "less" } | null {
  if (layout.pages === 0) return null;
  if (open >= layout.pages) return { kind: "less" };
  const counts = layout.pageCounts;
  const start = open < 0 ? Math.max(0, counts.length + open) : open;
  let hidden = 0;
  for (let i = start; i < counts.length; i += 1) {
    hidden += counts[i]!;
    if (hidden >= PAGE_SIZE) return { kind: "more", count: PAGE_SIZE };
  }
  return { kind: "more", count: hidden };
}

/** Needs you: yellow rows first, then blue, across projects in project order; at most 3 shown. */
export function needsYou(projects: readonly CapProject[]): { shown: CapChat[]; rest: CapChat[]; more: number } {
  const waiting: CapChat[] = [];
  const unread: CapChat[] = [];
  for (let p = 0; p < projects.length; p += 1) {
    const chats = projects[p]!.chats;
    for (let c = 0; c < chats.length; c += 1) {
      const chat = chats[c]!;
      if (chat.state === "waiting") waiting.push(chat);
      else if (chat.state === "unread") unread.push(chat);
    }
  }
  const shown: CapChat[] = [];
  const rest: CapChat[] = [];
  for (let i = 0; i < waiting.length; i += 1) {
    if (shown.length < NEEDS_YOU_CAP) shown.push(waiting[i]!);
    else rest.push(waiting[i]!);
  }
  for (let i = 0; i < unread.length; i += 1) {
    if (shown.length < NEEDS_YOU_CAP) shown.push(unread[i]!);
    else rest.push(unread[i]!);
  }
  return { shown, rest, more: rest.length };
}
