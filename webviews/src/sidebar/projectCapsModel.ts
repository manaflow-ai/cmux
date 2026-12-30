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

/** 0 pinned, 1 waiting (yellow), 2 unread (blue): the rows that float, in that order. */
const floatRank = (chat: CapChat) => (chat.pinned ? 0 : chat.state === "waiting" ? 1 : chat.state === "unread" ? 2 : 3);

/** Always shown whatever the cap, and never counted against it. */
export const isActive = (chat: CapChat) => chat.pinned === true || chat.selected === true || chat.state !== "idle";

/**
 * The project's rows in display order, each tagged with the page that reveals it. Pinned, then
 * waiting (yellow), then unread (blue) float to the top in recency order; the rest keep recency
 * order. Active rows are page 0 and leave the cap alone; quiet rows fill the 5-row cap, then pages
 * of 20, and a last page of one row joins the page before it.
 */
export function layoutProject(chats: readonly CapChat[]): ProjectLayout {
  const pinned: CapChat[] = [];
  const waiting: CapChat[] = [];
  const unread: CapChat[] = [];
  let quietTotal = 0;
  for (let i = 0; i < chats.length; i += 1) {
    const chat = chats[i]!;
    const rank = floatRank(chat);
    if (rank === 0) pinned.push(chat);
    else if (rank === 1) waiting.push(chat);
    else if (rank === 2) unread.push(chat);
    else if (!isActive(chat)) quietTotal += 1;
  }
  const pageCounts: number[] = [];
  for (let left = quietTotal - RECENT_CAP; left > 0; left -= PAGE_SIZE) pageCounts.push(Math.min(PAGE_SIZE, left));
  // One row over a limit shows whole: fold a last page of one into the page before it (or the cap).
  if (pageCounts.length > 0 && pageCounts[pageCounts.length - 1] === 1) {
    pageCounts.pop();
    if (pageCounts.length > 0) pageCounts[pageCounts.length - 1]! += 1;
  }
  let hiddenTotal = 0;
  for (let i = 0; i < pageCounts.length; i += 1) hiddenTotal += pageCounts[i]!;
  const rows: CapRow[] = [];
  for (let i = 0; i < pinned.length; i += 1) rows.push({ chat: pinned[i]!, page: 0 });
  for (let i = 0; i < waiting.length; i += 1) rows.push({ chat: waiting[i]!, page: 0 });
  for (let i = 0; i < unread.length; i += 1) rows.push({ chat: unread[i]!, page: 0 });
  let quiet = 0;
  let curPage = 0;
  let curEnd = quietTotal - hiddenTotal;
  for (let i = 0; i < chats.length; i += 1) {
    const chat = chats[i]!;
    if (floatRank(chat) < 3) continue;
    if (isActive(chat)) {
      rows.push({ chat, page: 0 });
    } else {
      while (curPage < pageCounts.length && quiet >= curEnd) {
        curEnd += pageCounts[curPage]!;
        curPage += 1;
      }
      rows.push({ chat, page: curPage });
      quiet += 1;
    }
  }
  return { rows, pages: pageCounts.length, pageCounts };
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
  const start = open < 0 ? Math.max(0, layout.pageCounts.length + open) : open;
  let hidden = 0;
  for (let i = start; i < layout.pageCounts.length; i += 1) hidden += layout.pageCounts[i]!;
  return { kind: "more", count: Math.min(PAGE_SIZE, hidden) };
}

/** Needs you: yellow rows first, then blue, across projects in project order; at most 3 shown. */
export function needsYou(projects: readonly CapProject[]): { shown: CapChat[]; rest: CapChat[]; more: number } {
  const shown: CapChat[] = [];
  const rest: CapChat[] = [];
  const unread: CapChat[] = [];
  for (let i = 0; i < projects.length; i += 1) {
    const chats = projects[i]!.chats;
    for (let j = 0; j < chats.length; j += 1) {
      const chat = chats[j]!;
      if (chat.state === "waiting") {
        if (shown.length < NEEDS_YOU_CAP) shown.push(chat);
        else rest.push(chat);
      } else if (chat.state === "unread") {
        unread.push(chat);
      }
    }
  }
  for (let i = 0; i < unread.length; i += 1) {
    const chat = unread[i]!;
    if (shown.length < NEEDS_YOU_CAP) shown.push(chat);
    else rest.push(chat);
  }
  return { shown, rest, more: rest.length };
}
