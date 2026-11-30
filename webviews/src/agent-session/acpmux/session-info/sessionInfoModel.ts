import { type ChatColumn } from "../chatWidth";
import { type AcpmuxRow, transcriptColumn } from "../model";
import { tryChipHost } from "../chips/host";
import { PrefixFold } from "../conversation/prefixFlatMap";

/// Where Session Info goes (Settings `agentPane.display.sessionInfo.placement`): `overlay` (default) floats in the chat's right gutter, `push` always moves the chat aside, `inline` is a band atop the transcript in the chat's own flow, with no side panel, glass or cut (Leo, 2026-11-19: "you guys
/// should be customizing the tabs/sidebars a lot deeper too. prob likewise the session info").
export type SessionInfoPlacement = "push" | "overlay" | "inline";
/// Whether Session Info draws as the band atop the transcript (SessionInfoPresence portals it into the chat's stage).
export const inlines = (placement: SessionInfoPlacement) => placement === "inline";

/// The narrowest chat a push leaves: a pushed panel narrows to keep it, down to the panel's own minimum.
export const PUSH_MIN_CHAT = 440;
/// The room the panel keeps from the pane's right edge and, when floating, from the transcript's column (sessionInfo.css --acpmux-session-info-inset).
export const FLOAT_MARGIN = 8;
export const pushes = (placement: SessionInfoPlacement) => placement === "push";

/// The narrowest a pushed panel gets in a tight pane: below the drag minimum (SESSION_INFO_WIDTH.min), but as wide as the live preview card (computerUsePreview.css, 180px). At 260px in a 370px pane the chat kept ~100px, with its "Not sent" line, Retry and composer under the panel (cmuxterm-hq#6137; Leo, 2026-11-02: "THE FUCKING SESSION INFO NOT
/// FUCKING PUSH THE LAYOUT LEFT").
export const PUSH_PANEL_MIN = 200;

/// A pushed panel's width: narrowed so the chat keeps PUSH_MIN_CHAT beside it and its margin, down to PUSH_PANEL_MIN, never past the pane less margins. Chat and panel never overlap.
export const pushedWidth = (paneWidth: number, width: number) =>
  paneWidth <= 0
    ? width
    : Math.max(
        0,
        Math.min(
          width,
          Math.max(PUSH_PANEL_MIN, paneWidth - PUSH_MIN_CHAT - FLOAT_MARGIN),
          paneWidth - 2 * FLOAT_MARGIN,
        ),
      );

/// Whether the pane holds a readable chat (PUSH_MIN_CHAT) beside the narrowest panel: the push/overlay boundary (sessionInfoStage). Below it, Session Info won't open from saved state alone (new chat, relaunch, narrowed pane); it waits for the person's toggle. Unmeasured (0) counts as room.
export const sessionInfoFits = (paneWidth: number) =>
  paneWidth <= 0 || paneWidth - PUSH_PANEL_MIN - FLOAT_MARGIN >= PUSH_MIN_CHAT;

/// A handoff review's form (handoff/styles.css: 760px) replaces the transcript and is wider than the column.
export const HANDOFF_FORM_WIDTH = 760;
/// The form's clearance from each pane edge (handoff/styles.css `min(760px, calc(100% - 36px))`).
export const HANDOFF_FORM_EDGE = 18;
/// The floating panel's right gutter: the transcript's (model.ts transcriptColumn), or with `wide` the handoff form's.
const gutterOf = (paneWidth: number, column?: ChatColumn, wide = false) => {
  const columnInset = transcriptColumn(paneWidth, column).inset;
  return wide
    ? Math.min(columnInset, (paneWidth - Math.min(HANDOFF_FORM_WIDTH, paneWidth - 2 * HANDOFF_FORM_EDGE)) / 2)
    : columnInset;
};

/// Whether the floating panel would lie over the chat's column: the gutter cannot hold it and its margins. Normally it then pushes (sessionInfoPushes); where it still floats (short pane popover, handoff form), the card stops above the composer's stack so it never covers the composer.
export const sessionInfoOverChat = (paneWidth: number, width: number, column?: ChatColumn, wide = false) => {
  if (paneWidth <= 0 || width <= 0) return false;
  return width + 2 * FLOAT_MARGIN > gutterOf(paneWidth, column, wide);
};

/// Below this pane height, a panel over the chat is a popover: it hides on a click elsewhere and covers the composer. A taller pane keeps the card above the composer, its foot animating with the composer's top (sessionInfo.css) (Leo, 2026-10-31: "THE FACT THIS SHIT FUCKING EXPANDS WHEN THE
/// COMPOSER GROWS OR SHRINKS IS... ok i guess but i feel like should have an animation... sometimes
/// the claude code/chatgpt desktop just straight up make it a popover that hides when you click away
/// when the viewport is indeed too small"). Reads pane height only, so a long draft never switches modes.
export const POPOVER_BELOW_HEIGHT = 520;

/// Whether the floating panel is a popover (POPOVER_BELOW_HEIGHT): over the chat in a short pane. It shows only when the person opens it (SessionInfoPresence `asked`), never from saved state alone.
export const sessionInfoPopover = (paneHeight: number, overChat: boolean) =>
  overChat && paneHeight > 0 && paneHeight < POPOVER_BELOW_HEIGHT;

/// Where Session Info goes, by pane width (Leo, 2026-11-03: "but you should still be able to have
/// it be an overlay... we previously had all that behaviour logic going from not affecting layout at
/// all -> gradually pushing into the chat layout -> overlay"):
/// - `float`: the gutter holds it; the chat does not move (Leo, 2026-10-31: "why
///   is the session info thing still pushing my layout when it doesnt need to???").
/// - `push`: the gutter can't hold it, and pushing keeps the column at its no-panel width (pushKeepsColumn): it pushes by only what the gutter lacks (pushedRoom), so text never rewraps (Leo, 2026-11-03: "the agent
///   chat's horizontal width shouldn't be shifted its position sure but it itself and its text
///   shouldn't be affected by the session info if it would need to be then session info should be an
///   overlay").
/// - `overlay`: pushing would narrow the column, so it lies over the chat above the composer (popover in a short pane, POPOVER_BELOW_HEIGHT). Short panes and a handoff's wide form never push.
/// With Settings Push always: `push` where the whole room keeps the column's width, else `overlay`. `overflow` is how far drawn chat content reaches past the expected column (chatContentOverflow): a panel that would cover any row or the composer does not float.
export type SessionInfoStage = "float" | "push" | "overlay";
export const sessionInfoStage = (
  placement: SessionInfoPlacement,
  pane: { width: number; height: number },
  width: number,
  column?: ChatColumn,
  wide = false,
  overflow = 0,
): SessionInfoStage => {
  if (!pushes(placement)) {
    // Where the gutter holds the panel, the chat doesn't move; it pushes only when no room is left (Leo, 2026-11-09: "if it has enough space, then don't push the layout. Don't make it affect
    // the layout. You only push when you don't have any space left").
    if (!sessionInfoOverChat(pane.width, width + (wide ? 0 : Math.max(0, overflow)), column, wide)) return "float";
    if (wide || sessionInfoPopover(pane.height, true) || !sessionInfoFits(pane.width)) return "overlay";
  }
  const room = pushedRoom(pane.width, pushedWidth(pane.width, width), column, overflow, pushes(placement));
  return pushKeepsColumn(pane.width, room, column) ? "push" : "overlay";
};

/// The room Find in Chat's bar keeps from the chat's right edge (conversation.css .acpmux-find__bar).
export const SESSION_INFO_CLEAR = "--acpmux-session-info-clear";

/// How far the panel's left edge lies inside the chat's right edge in every stage: panel plus margin, less the room a push takes (`room`, pushedRoom; 0 floating or overlaid). Find in Chat's bar keeps this clear (Leo, 2026-11-03: "oh no the command f overlaps with the session info..").
export const sessionInfoClear = (panelWidth: number, room: number) =>
  Math.max(0, Math.round(panelWidth + FLOAT_MARGIN - room));

/// Find in Chat's bar at its narrowest (ui/findPill.css: padding, icon, 40px field, count, separator, three buttons) and its inset from the column edges (--find-pill-inset).
export const FIND_BAR_MIN = 230;
export const FIND_BAR_INSET = 10;

/// Whether a chat `chatWidth` wide has no room for Find's narrowest bar beside the panel (`clear`, sessionInfoClear): Session Info then steps aside when Find opens (FIND_OPEN_EVENT), as for a diff in place; its toggle restores it. Unmeasured (0) counts as room.
export const findBarCramped = (chatWidth: number, clear: number) =>
  chatWidth > 0 && chatWidth - clear - 2 * FIND_BAR_INSET < FIND_BAR_MIN;

/// Whether a push that takes `room` from the chat's right end keeps the transcript's column at the
/// width it has in the whole pane (model.ts transcriptColumn): only the gutters shrink, so the column
/// moves left and no line of the chat wraps anew. While it pushes, the page pins the column to that
/// width (sessionInfo.css --acpmux-session-info-column), so no frame of the slide narrows it either.
// While it pushes, the page pins the column to its whole-pane width and centers it, unrounded, in the
// chat beside the panel (sessionInfo.css): so a push keeps the column whenever that width and the two
// minimum page edges fit in the chat. The column's own width scales with the pane between its 720px
// floor and 800px cap, and the old exact-width check refused every push there, so the panel lay over
// the prompts instead (Lucas, 2026-11-06: "we should also shift the chat to the left so that the
// session summary doesnt overlap with prompts", as Codex's panel shifts its chat).
export const pushKeepsColumn = (paneWidth: number, room: number, column?: ChatColumn) =>
  paneWidth <= 0 ||
  room <= 0 ||
  (room < paneWidth &&
    paneWidth - room >= transcriptColumn(paneWidth, column).width + 2 * transcriptColumn(0, column).inset);

/// Where the pinned column (whole-pane width `pinned`) ends in a chat `chatWidth` wide: centered, unrounded, never nearer the sides than the page edge (sessionInfo.css).
const pinnedColumnEnd = (chatWidth: number, pinned: number, edge: number) =>
  chatWidth - Math.max(edge, (chatWidth - pinned) / 2);

export const sessionInfoPushes = (
  placement: SessionInfoPlacement,
  pane: { width: number; height: number },
  width: number,
  column?: ChatColumn,
  wide = false,
  overflow = 0,
) => sessionInfoStage(placement, pane, width, column, wide, overflow) === "push";

/// Where the transcript's column ends in a chat `chatWidth` wide (model.ts transcriptColumn); never moves right as the chat widens.
const columnEnd = (chatWidth: number, column?: ChatColumn) => chatWidth - transcriptColumn(chatWidth, column).inset;

/// The room a pushed panel `panel` wide (pushedWidth) takes from the chat's right end: by default only what the gutter lacks, so the chat narrows gradually from 0 where the gutter stops holding the panel to panel plus margin (Leo, 2026-11-03: "gradually pushing into the
/// chat layout"). It is the least room keeping the transcript's column, and `overflow` past it, a margin clear of the panel. With `full` (Push always), panel plus margin. Stepped in 8px while the column needs only part of the panel: the column's inset is on the 4 grid (model.ts transcriptColumn, design/grid.md 5.5).
export const pushedRoom = (paneWidth: number, panel: number, column?: ChatColumn, overflow = 0, full = false) => {
  const all = panel + FLOAT_MARGIN;
  if (paneWidth <= 0) return all;
  // Panel widths are user-controlled, any pixel value. Keep the panel's 8px inset exact rather than rounding the room up: an odd drag width must not leave a gap (#33865).
  if (full) return all;
  // Pushed, the column keeps its whole-pane width, centered (pinnedColumnEnd). It takes only the room the gutter lacks (Leo, 2026-11-09: "You
  // only push when you don't have any space left").
  const pinned = transcriptColumn(paneWidth, column).width;
  const edge = transcriptColumn(0, column).inset;
  const end = paneWidth - panel - 2 * FLOAT_MARGIN - Math.max(0, overflow);
  if (columnEnd(paneWidth, column) <= end) return 0;
  if (paneWidth - all <= 0 || pinnedColumnEnd(paneWidth - all, pinned, edge) > end) return all;
  // Else the least room, in steps of 2, whose column still ends by `end`. The inset is a whole pixel (model.ts transcriptColumn); a coarser step lets a 1px wider panel flip between push and overlay mid-drag. ~300 steps at most, once per layout.
  let room = 2;
  while (room < all && pinnedColumnEnd(paneWidth - room, pinned, edge) > end) room += 2;
  // Once the chat would end under the panel itself, take the whole room: the chat's right edge, scrollbar included, is then the panel's left margin, as Push always draws it. A room within the margin of the panel is the whole room too.
  return room > panel - FLOAT_MARGIN ? all : room;
};
/// Chat content Session Info must never float over: transcript rows and the composer.
const CHAT_CONTENT = ".acpmux-main :is(.acpmux-row, .acpmux-composer-box)";

/// How far drawn chat content reaches past the right end of the column the model expects for a chat `chatWidth` wide (width less the transcript gutter, from the shell's left edge); 0 when inside. Read while floating or pushing by less than the full room (pushedRoom); the caller keeps the largest reading until the panel closes, so a push it causes never undoes it.
/// While pushed (`pinnedFrom`, the pane's width), the column is the pinned one (pinnedColumnEnd); measured against the chat's narrower column every row read as overflowing and the push took too much room.
export function chatContentOverflow(
  shell: HTMLElement,
  chatWidth: number,
  column?: ChatColumn,
  pinnedFrom?: number,
): number {
  if (chatWidth <= 0) return 0;
  const left = shell.getBoundingClientRect().left;
  const end =
    pinnedFrom && pinnedFrom > chatWidth
      ? pinnedColumnEnd(chatWidth, transcriptColumn(pinnedFrom, column).width, transcriptColumn(0, column).inset)
      : columnEnd(chatWidth, column);
  let reach = 0;
  for (const element of shell.querySelectorAll<HTMLElement>(CHAT_CONTENT)) {
    const { right, width } = element.getBoundingClientRect();
    if (width > 0) reach = Math.max(reach, right - left);
  }
  // Under half a pixel is the shell's sub-pixel offset, not content under the panel.
  return Math.max(0, Math.floor(reach - end + 0.5));
}

/// Whether Session Info shows: on (Debug Settings `agent.sessionInfo`), open (viewer's, in every chat tab), not stepped aside for a diff split, and only over the chat, never while a view replaces the pane (`covered`: a turn's diff in place hides the header and toggle).
export const sessionInfoShown = ({
  on,
  open,
  suppressed = false,
  covered = false,
}: {
  on: boolean;
  open: boolean;
  suppressed?: boolean;
  covered?: boolean;
}) => on && open && !suppressed && !covered;

/// The side panel beside the chat (conversation/ArtifactPanel.tsx), a child of the pane's shell, or the Background tasks column (backgroundTasks/BackgroundTasksPanel.tsx), which docks under it or replaces it at the same width.
export const SIDE_PANEL = ":scope > .acpmux-artifact, :scope > .acpmux-bg";

/// Session Info starts right below the header: the pane's tab row when the header is in it.
export function sessionInfoTopOffset(tabRowHeight: number): string {
  return tabRowHeight > 0 ? `${tabRowHeight}px` : "var(--acpmux-header-height, 28px)";
}

/// The chat's room in the pane: pane width less the side panel's beside the chat, plus that panel's width, which floating Session Info keeps clear of.
export type PaneRoom = { width: number; side: number; height: number };
export function paneRoom(shell: HTMLElement): PaneRoom {
  const side = shell.querySelector<HTMLElement>(SIDE_PANEL)?.offsetWidth ?? 0;
  return { width: Math.max(0, shell.clientWidth - side), side, height: shell.clientHeight };
}

/// How the panel lays out its sections. Leo, 2026-10-22: "and this session rail is tmi and too many
/// boxes?". It drew eight hairline cards; now none is a card, and Servers' rows head Background tasks. Gallery layouts (`agent-pane.chat-inspector` `layout-*`):
/// - `glance`, shipped: three hairline-separated blocks, no box: Environment's rows untitled, then Context and Connectors as one row each (open in place); Changes, Outputs; Subagents, Background tasks.
/// - `rules`: every section titled, Environment too, hairline between each.
/// - `groups`: `glance`'s blocks, each one hairline card.
export type RailLayout = "glance" | "rules" | "groups";
export const RAIL_LAYOUT: RailLayout = "glance";

export const SESSION_INFO_TOGGLE = "button.acpmux-session-info-toggle";
/// Targets a press may land on without hiding the popover: panel-opened menus, popups and dialogs
/// rendered in a portal.
export const DISMISS_KEEPERS =
  'dialog[open], [role="dialog"], [role="alertdialog"], [role="menu"], [role="listbox"], .ui-popup';

/// Tool call ids in `rows`. Rows are re-read only past the kept prefix; the set is rebuilt only when ids change (PrefixFold).
export const toolCallIds = (rows: readonly AcpmuxRow[]): ReadonlySet<string> => callIds.read(rows);
const NO_IDS: readonly string[] = [];
const rowCallIds = new WeakMap<AcpmuxRow, { readonly items: AcpmuxRow["items"]; readonly ids: readonly string[] }>();
const callIds = new PrefixFold<AcpmuxRow, string, ReadonlySet<string>>(
  (row) => {
    if (!row.items?.length) return NO_IDS;
    const kept = rowCallIds.get(row);
    if (kept?.items === row.items) return kept.ids;
    const ids = row.items.flatMap((item) => (item.tool?.id ? [item.tool.id] : []));
    rowCallIds.set(row, { items: row.items, ids });
    return ids;
  },
  (ids) => new Set(ids),
);

/// Opens an Outputs file like the reply's path chip (`link.openPath`); false if the host refused.
export const openOutputFile = (path: string) => tryChipHost("link.openPath", { path });
