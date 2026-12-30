import { githubFolderRepo } from "./githubRepos";

/// A run of the list's rows that stays together: a repository's rows, an added repository, a machine folder. `ids`:
/// the folders it stands for (a repository's every member, shown or folded), which name it across a late change of
/// its repository's details.
export type RowBlock = { key: string; rows: string[]; ids: string[] };

/// The rows the menu showed at its first paint with rows: each folder's place, the rows themselves, and the folded or
/// opened repositories they were drawn with.
export type ShownRows = {
  places: ReadonlyMap<string, number>;
  rows: ReadonlySet<string>;
  folds: unknown;
  /** Exact blocks array this snapshot was captured from when all block ids and rows were disjoint. */
  source?: readonly RowBlock[];
  /** Flattened rows of `source`, returned directly when `keptRows` receives the same `source`. */
  ordered?: string[];
};

export function shownRows(blocks: readonly RowBlock[], folds: unknown): ShownRows {
  const places = new Map<string, number>();
  const rows = new Set<string>();
  const ordered: string[] = [];
  let disjoint = true;
  for (let at = 0; at < blocks.length; at += 1) {
    const block = blocks[at]!;
    if (block.ids.length === 0) disjoint = false;
    for (let i = 0; i < block.ids.length; i += 1) {
      const id = block.ids[i]!;
      if (places.has(id)) disjoint = false;
      else places.set(id, at);
    }
    for (let i = 0; i < block.rows.length; i += 1) {
      const row = block.rows[i]!;
      if (rows.has(row)) disjoint = false;
      else rows.add(row);
      ordered.push(row);
    }
  }
  return disjoint ? { places, rows, folds, source: blocks, ordered } : { places, rows, folds };
}

/// The list as `kept` showed it, while the menu stays open with nothing typed (cmux#53226: rows moved under the
/// pointer as chats, folders and repositories arrived or re-sorted, and the menu grows up from its chip, so even a row
/// added at the end moved every row above it). Each block keeps its place and its rows, found by its folders, so a
/// repository whose details arrive late is the same block. Its lead row is always the live one: a main checkout that
/// arrives under an open repository's listed worktrees leads it, with its disclosure, and the rows under it move down
/// one (the repository's row is the main checkout's, cmux#53226); its other rows keep their shown order. A block that arrives later waits for the next
/// open, except the current folder's (listed after the kept ones); a block that went away leaves.
export function keptRows(kept: ShownRows, blocks: readonly RowBlock[], current: string | undefined): string[] {
  if (kept.source === blocks && kept.ordered) return kept.ordered;
  const placed: { at: number; rows: string[] }[] = [];
  const late: string[] = [];
  const keptOrder = new Map<string, number>();
  let orderIndex = 0;
  for (const row of kept.rows) keptOrder.set(row, orderIndex++);
  for (let b = 0; b < blocks.length; b += 1) {
    const block = blocks[b]!;
    let at: number | undefined;
    for (let i = 0; i < block.ids.length; i += 1) {
      const place = kept.places.get(block.ids[i]!);
      if (place !== undefined && (at === undefined || place < at)) at = place;
    }
    if (at === undefined) {
      if (current !== undefined && block.ids.includes(current)) {
        for (let i = 0; i < block.rows.length; i += 1) late.push(block.rows[i]!);
      }
      continue;
    }
    // The live lead first (it carries the repository's disclosure), then the other rows as they were shown.
    const blockRows = block.rows;
    if (blockRows.length === 0) {
      placed.push({ at, rows: [] });
      continue;
    }
    const others: string[] = [];
    for (let i = 1; i < blockRows.length; i += 1) {
      const row = blockRows[i]!;
      if (keptOrder.has(row)) others.push(row);
    }
    if (others.length > 1) others.sort((a, b) => keptOrder.get(a)! - keptOrder.get(b)!);
    const outRows: string[] = [blockRows[0]!];
    for (let i = 0; i < others.length; i += 1) outRows.push(others[i]!);
    placed.push({ at, rows: outRows });
  }
  if (placed.length > 1) placed.sort((left, right) => left.at - right.at);
  const out: string[] = [];
  for (let i = 0; i < placed.length; i += 1) {
    const rows = placed[i]!.rows;
    for (let r = 0; r < rows.length; r += 1) out.push(rows[r]!);
  }
  for (let i = 0; i < late.length; i += 1) out.push(late[i]!);
  return out;
}

/// The one place a location's icon is chosen: GitHub's mark only for a repository from the GitHub connection
/// (`github:owner/name`), which is no folder here. Any folder on this Mac, or on a Cloud machine, is a folder: a
/// clone or a worktree whose `origin` is on GitHub too (cmux#53226).
export function isGitHubLocation(location: string | undefined): boolean {
  return githubFolderRepo(location) !== undefined;
}
