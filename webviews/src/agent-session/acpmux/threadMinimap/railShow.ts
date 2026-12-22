// What the prompt rail shows and its head control: the two settings, read by chatDisplay.ts and the
// rail (model.ts `railEntries`, ThreadMinimap.tsx). No imports, so both can read it.

/// What the rail shows (Settings > Agent Chat > Prompt Rail Shows, `agentPane.display.rail.show`), picked
/// from its right-click menu or its head control (Leo, 2026-11-21: "left side scroll prompt rail shows your
/// prompts. why cant you see an agents'? why cant you filter it? customize it immediately?"). One list at a
/// time, every tick drawn alike, so the rail keeps its one column (threadMinimap.css): `prompts` is the rail
/// as it was (every prompt); `mine` and `received` split it by sender; `replies` is a tick per agent reply;
/// `everything` puts each reply after its prompt; the rest keep the turns that used tools, edited files,
/// failed or started subagents, each at its reply.
export const RAIL_SHOWS = [
  "prompts",
  "mine",
  "received",
  "replies",
  "everything",
  "errors",
  "edits",
  "tools",
  "subagents",
] as const;
export type RailShow = (typeof RAIL_SHOWS)[number];
export const DEFAULT_RAIL_SHOW: RailShow = "prompts";
export const isRailShow = (value: unknown): value is RailShow => RAIL_SHOWS.includes(value as RailShow);

export const RAIL_SHOW_KEY = "agentPane.display.rail.show";

/// Settings > Agent Chat > Prompt Rail Button, off by default: a small control at the rail's head, drawn
/// only while the pointer is on the rail (or a filter is on), that names what the rail shows and opens
/// the same choices as its right-click menu.
export const RAIL_CONTROL_KEY = "agentPane.display.rail.control";

const RAIL_SHOW_GROUPS: readonly (readonly RailShow[])[] = [
  ["prompts", "mine", "received"],
  ["replies", "everything"],
  ["errors", "edits", "tools", "subagents"],
];

export interface RailShowMenuItem {
  show: RailShow;
  checked: boolean;
  disabled: boolean;
  separatorBefore: boolean;
}

/// Compact list of show choices for the rail's right-click menu and head control:
/// - Omits 0-match filters (`!offered.has(each)`) unless `each === show`, so an active global filter
///   stays visible and checked when switching to a chat with no matches.
/// - Omits redundant `"mine"` when `"received"` is not offered (unless `show === "mine"`), since
///   My Prompts and All Prompts are identical without incoming agent messages.
/// - Emits `separatorBefore` only when both a prior group and the current group have visible items.
export function railShowMenuItems(show: RailShow, offered: ReadonlySet<RailShow>): RailShowMenuItem[] {
  const items: RailShowMenuItem[] = [];
  let hasPriorGroup = false;
  for (const group of RAIL_SHOW_GROUPS) {
    let addedInGroup = false;
    for (const each of group) {
      const available = offered.has(each);
      if (each !== show) {
        if (!available) continue;
        if (each === "mine" && !offered.has("received")) continue;
      }
      items.push({
        show: each,
        checked: each === show,
        disabled: !available,
        separatorBefore: hasPriorGroup && !addedInGroup,
      });
      addedInGroup = true;
    }
    if (addedInGroup) hasPriorGroup = true;
  }
  return items;
}
