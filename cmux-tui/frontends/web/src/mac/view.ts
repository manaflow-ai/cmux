// Pure choices of the Mac web client: which rows show, and which workspace, pane and tab.
import type { MacPane, MacRow, MacScreen, MacTab, MacWorkspace } from "./session";

export interface Picks {
  workspace: string | null;
  screens: Record<string, number>;
  panes: Record<number, number>;
  tabs: Record<number, number>;
}

/** Rows to draw: a folded group hides its members, archived rows stay out, and a search shows
 * matching workspaces wherever they are. */
export function visibleRows(
  rows: readonly MacRow[],
  workspaces: ReadonlyMap<string, MacWorkspace>,
  folded: Readonly<Record<string, boolean>>,
  query: string,
): MacRow[] {
  const needle = query.trim().toLowerCase();
  if (needle)
    return rows.flatMap((row) =>
      row.type === "workspace" && workspaces.get(row.key)?.name.toLowerCase().includes(needle)
        ? [{ ...row, depth: 0, group: undefined }]
        : [],
    );
  const closed = new Set(
    rows.flatMap((row) => (row.type === "group" && (folded[row.id] ?? row.collapsed) ? [row.id] : [])),
  );
  return rows.filter((row) => row.type !== "workspace" || (!row.archived && !(row.group && closed.has(row.group))));
}

/** The person's choice while it exists, else what the Mac shows. */
export function pickScreen(workspace: MacWorkspace, picks: Picks): MacScreen | null {
  return workspace.screens.find(({ id }) => id === picks.screens[workspace.key]) ?? workspace.screens[0] ?? null;
}
export function pickPane(screen: MacScreen, picks: Picks): MacPane | null {
  return (
    screen.panes.find(({ id }) => id === picks.panes[screen.id]) ??
    screen.panes.find(({ id }) => id === screen.activePane) ??
    screen.panes[0] ??
    null
  );
}
export function pickTab(pane: MacPane, picks: Picks): MacTab | null {
  return (
    pane.tabs.find(({ surface }) => surface === picks.tabs[pane.id]) ?? pane.tabs[pane.active] ?? pane.tabs[0] ?? null
  );
}

export interface Place {
  workspace: string;
  screen: number;
  pane: number;
  surface: number;
}

/** Where a surface is: a new terminal's answer names only its surface. */
export function locate(workspaces: ReadonlyMap<string, MacWorkspace>, surface: number): Place | null {
  for (const workspace of workspaces.values())
    for (const screen of workspace.screens)
      for (const pane of screen.panes)
        if (pane.tabs.some((tab) => tab.surface === surface))
          return { workspace: workspace.key, screen: screen.id, pane: pane.id, surface };
  return null;
}

export function goTo(picks: Picks, place: Place): Picks {
  return {
    workspace: place.workspace,
    screens: { ...picks.screens, [place.workspace]: place.screen },
    panes: { ...picks.panes, [place.screen]: place.pane },
    tabs: { ...picks.tabs, [place.pane]: place.surface },
  };
}
