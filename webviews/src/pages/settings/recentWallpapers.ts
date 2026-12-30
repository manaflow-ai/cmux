// Appearance > Background shelf: the middle tiles (between None, Desktop and Shuffle) show the
// presets until the person picks wallpapers, then their latest picks. A pick already on the shelf
// stays where it is, so a tile never moves under the pointer; a pick from elsewhere (the gallery,
// Upload, another surface) goes first and the oldest tile drops off the end.

export const RECENT_WALLPAPERS_STORAGE_KEY = "cmux.settings.recentWallpapers";
export const SHELF_SLOTS = 3;
/** Picks kept beyond the shelf, so ids with no tile now (catalog still loading, a deleted file) leave room for others. */
export const MAX_REMEMBERED = 8;

/** Values of `appearance.background` that are not one picture a person picked. */
const NOT_PICTURES = new Set(["none", "desktop", "daily", "appearance", "schedule"]);
const ALWAYS_TRUE = () => true;
const EMPTY_RECENTS: readonly string[] = [];

/** Whether `id` is one picture the person picked (not none, Desktop, a mode or a shuffle). */
export function isPickedPicture(id: string): boolean {
  return id !== "" && !NOT_PICTURES.has(id) && !id.startsWith("folder:");
}

/** The middle tiles: recent picks first, then presets, each id once, `slots` at most. */
export function shelfMiddle(
  recents: readonly string[],
  presets: readonly string[],
  slots: number = SHELF_SLOTS,
): string[] {
  const out: string[] = [];
  if (slots <= 0) return out;
  for (let i = 0; i < recents.length; i += 1) {
    if (out.length >= slots) return out;
    const id = recents[i]!;
    if (!out.includes(id)) out.push(id);
  }
  for (let i = 0; i < presets.length; i += 1) {
    if (out.length >= slots) break;
    const id = presets[i]!;
    if (!out.includes(id)) out.push(id);
  }
  return out;
}

/** The recent list once `current` shows: the same list when `current` is no pick, cannot show, or
 * is already on the shelf; else `current` first. `canShow` tells which ids have a tile now. */
export function rememberPick(
  recents: readonly string[],
  presets: readonly string[],
  current: string,
  canShow: (id: string) => boolean = ALWAYS_TRUE,
): readonly string[] {
  if (!isPickedPicture(current) || !canShow(current)) return recents;
  const shelf: string[] = [];
  for (let i = 0; i < recents.length; i += 1) {
    const id = recents[i]!;
    if (!canShow(id) || shelf.includes(id)) continue;
    if (id === current) return recents;
    shelf.push(id);
    if (shelf.length >= SHELF_SLOTS) break;
  }
  if (shelf.length < SHELF_SLOTS) {
    for (let i = 0; i < presets.length; i += 1) {
      const id = presets[i]!;
      if (shelf.includes(id)) continue;
      if (id === current) return recents;
      shelf.push(id);
      if (shelf.length >= SHELF_SLOTS) break;
    }
  }
  const next: string[] = [current];
  for (let i = 0; i < recents.length; i += 1) {
    if (next.length >= MAX_REMEMBERED) break;
    const id = recents[i]!;
    if (id !== current) next.push(id);
  }
  return next;
}

let cachedRecentWallpapers: { raw: string | null; list: readonly string[] } | undefined;

export function readRecentWallpapers(): string[] {
  try {
    const raw = window.localStorage.getItem(RECENT_WALLPAPERS_STORAGE_KEY);
    if (cachedRecentWallpapers && cachedRecentWallpapers.raw === raw) return cachedRecentWallpapers.list.slice();
    if (raw === null) {
      cachedRecentWallpapers = { raw, list: EMPTY_RECENTS };
      return [];
    }
    const parsed: unknown = JSON.parse(raw);
    const list: string[] = [];
    if (Array.isArray(parsed)) {
      for (const id of parsed) {
        if (list.length >= MAX_REMEMBERED) break;
        if (typeof id === "string" && isPickedPicture(id)) list.push(id);
      }
    }
    cachedRecentWallpapers = { raw, list };
    return list.slice();
  } catch {
    return [];
  }
}

export function writeRecentWallpapers(recents: readonly string[]): void {
  try {
    const serialized = JSON.stringify(recents);
    const existing = window.localStorage.getItem(RECENT_WALLPAPERS_STORAGE_KEY);
    if (existing === serialized && cachedRecentWallpapers && cachedRecentWallpapers.raw === serialized) {
      return;
    }
    const list: string[] = [];
    for (let i = 0; i < recents.length && list.length < MAX_REMEMBERED; i += 1) {
      const id = recents[i]!;
      if (isPickedPicture(id)) list.push(id);
    }
    if (existing !== serialized) {
      window.localStorage.setItem(RECENT_WALLPAPERS_STORAGE_KEY, serialized);
    }
    cachedRecentWallpapers = { raw: serialized, list };
  } catch {
    // Ignore storage failures in restricted contexts.
  }
}
