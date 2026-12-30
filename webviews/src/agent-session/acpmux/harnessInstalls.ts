// One row per installed agent CLI (Lawrence 2026-11-19, msg 42278: "there are duplicates sometimes").
// acpmux reports health per harness profile, and two profiles can run one binary: its `cmux` profile
// (the router fallback) runs the same ~/.local/bin/claude as `claude`. A list of updates is a list of
// binaries, so it shows that binary once, named for the agent it is, never for the profile ("Cmux").
// The pick never waits on the catalog: the same rows always give the same list. Used by the model
// menus' Harness updates (harnessUpdateList.ts) and Settings > Agents' update cards.
import { agentKey } from "../shared/agentKey";
import { knownAgentName } from "./agents";

/// The fields of a health row (`_acpmux/harness/health`) that say which install it is.
export type InstallRow = {
  id: string;
  /// Where acpmux found the program.
  path?: string | null;
  /// The npm package or Homebrew formula behind it.
  package?: string | null;
  update?: { command: string } | null;
};

function pathKey(row: InstallRow): string | undefined {
  return row.path ? `path:${row.path}\u0000${row.package ?? ""}` : undefined;
}

function updateKey(row: InstallRow): string | undefined {
  return row.update?.command ? `update:${row.update.command}` : undefined;
}

/// Whether two health rows are one install.
export function sameInstall(a: InstallRow, b: InstallRow): boolean {
  if (a.path && b.path && a.path === b.path && (a.package ?? "") === (b.package ?? "")) return true;
  const ac = a.update?.command;
  const bc = b.update?.command;
  if (ac && bc && ac === bc) return true;
  if (!a.path && !ac && !b.path && !bc) return a.id === b.id;
  return false;
}

function programOf(row: InstallRow): string | undefined {
  const path = row.path;
  if (!path) return undefined;
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return undefined;
  const slash = path.lastIndexOf("/", end - 1);
  return slash < 0 && end === path.length ? path : path.slice(slash + 1, end);
}

/// How well a row's id names the program it runs: 0 the program itself (`claude`), 1 a variant of
/// its agent (`claude-sr`), 2 a profile that wraps another agent's program (`cmux`).
function fit(row: InstallRow): number {
  const program = programOf(row);
  if (!program || row.id === program) return 0;
  return agentKey(row.id) === agentKey(program) ? 1 : 2;
}

/// Groups `rows` by shared install (connected components over path+package and update command),
/// preserving the order in which each install's first row appeared.
export function groupByInstall<T extends InstallRow>(rows: readonly T[]): T[][] {
  if (rows.length === 0) return [];
  const groups: T[][] = [];
  const byKey = new Map<string, T[]>();
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    const pk = pathKey(row);
    const uk = updateKey(row);
    if (!pk && !uk) {
      const ik = `id:${row.id}`;
      let group = byKey.get(ik);
      if (!group) {
        group = [];
        groups.push(group);
        byKey.set(ik, group);
      }
      group.push(row);
      continue;
    }
    const g1 = pk ? byKey.get(pk) : undefined;
    const g2 = uk ? byKey.get(uk) : undefined;
    let group: T[];
    if (g1 && g2) {
      group = g1;
      if (g1 !== g2) {
        // A row that joins two groups (one by path, one by command) makes them one.
        for (let j = 0; j < g2.length; j += 1) g1.push(g2[j]!);
        const idx = groups.indexOf(g2);
        if (idx >= 0) groups.splice(idx, 1);
        for (const [key, value] of byKey) if (value === g2) byKey.set(key, g1);
      }
    } else if (g1) {
      group = g1;
    } else if (g2) {
      group = g2;
    } else {
      group = [];
      groups.push(group);
    }
    group.push(row);
    if (pk) byKey.set(pk, group);
    if (uk) byKey.set(uk, group);
  }
  return groups;
}

/// Picks the best row from an install group: preferred first, then best program fit, then shortest id.
export function bestRowInInstallGroup<T extends InstallRow>(
  group: readonly T[],
  prefer: (row: T) => boolean = () => true,
): T {
  let best = group[0]!;
  if (group.length === 1) return best;
  let bestPref = prefer(best) ? 0 : 1;
  let bestFit = fit(best);
  let bestLen = best.id.length;
  for (let i = 1; i < group.length; i += 1) {
    const row = group[i]!;
    const pref = prefer(row) ? 0 : 1;
    if (pref > bestPref) continue;
    const rowFit = fit(row);
    if (pref === bestPref && rowFit > bestFit) continue;
    const rowLen = row.id.length;
    if (pref === bestPref && rowFit === bestFit && (rowLen > bestLen || (rowLen === bestLen && row.id >= best.id))) {
      continue;
    }
    best = row;
    bestPref = pref;
    bestFit = rowFit;
    bestLen = rowLen;
  }
  return best;
}

/// `rows` with each install once, in the order its first row came: the row of each that `prefer`
/// takes (the menus' offered harnesses), then the one whose id is its program, then the shortest id.
export function oneRowPerInstall<T extends InstallRow>(
  rows: readonly T[],
  prefer: (row: T) => boolean = () => true,
): T[] {
  const groups = groupByInstall(rows);
  const out: T[] = [];
  for (let i = 0; i < groups.length; i += 1) out.push(bestRowInInstallGroup(groups[i]!, prefer));
  return out;
}

/// The name a row's update shows: the agent its program is when its id names no agent this app
/// knows but its program does (`cmux` running `claude` is "Claude Code"), else `nameFor(id)`.
export function installName(row: InstallRow, nameFor: (id: string) => string): string {
  const program = programOf(row);
  if (!knownAgentName(row.id) && program) {
    const known = knownAgentName(program);
    if (known) return known;
  }
  return nameFor(row.id);
}
