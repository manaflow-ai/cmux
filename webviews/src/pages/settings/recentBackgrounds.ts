// The Background card's Recent strip (Leo, 2026-11-22: "i at least want the choosing between
// rotating background folders and past selected and whatever i remember i set it and then it was
// cumbersome back then to switch back"). The list is appearance.backgroundRecents, which the
// daemon's settings write keeps (cmux-config store/write.rs, newest first, at most 8), so a change
// from the CLI, the palette or this page is in it alike; the page only draws it and writes
// appearance.background on a click.
import { BACKGROUND_KEY, DYNAMIC_KEY, FOLDER_PREFIX, type WallpaperWrite } from "./wallpaperSwitch";

export const RECENTS_KEY = "appearance.backgroundRecents";

/** What a recent tile draws: a folder tile, the shuffle, no picture, a mode, or a thumbnail. */
export type RecentKind = "folder" | "shuffle" | "none" | "mode" | "picture";
export type RecentTile = { id: string; kind: RecentKind; title: string };

type Titled = { id: string; title: string };

const PREFIX_RE = /^(?:folder|system|file):/;

/** A recent pick's writes: the background, and sun mode off as Switch Automatically's Off turns it,
 * so a static picture never keeps appearance.backgroundDynamic "time" (the CLI's `back` does the same). */
export function recentWrites(id: string, dynamic: unknown): WallpaperWrite[] {
  return dynamic === "time"
    ? [
        [BACKGROUND_KEY, id],
        [DYNAMIC_KEY, null],
      ]
    : [[BACKGROUND_KEY, id]];
}

/** The kind of a background id, as the strip draws it. */
export function recentKind(id: string): RecentKind {
  if (id.startsWith(FOLDER_PREFIX)) return "folder";
  if (id === "daily") return "shuffle";
  if (id === "none") return "none";
  if (id === "appearance" || id === "schedule") return "mode";
  return "picture";
}

/** The last name of a folder: or file: path, else the id. */
export function lastName(id: string): string {
  const clean = id.replace(PREFIX_RE, "");
  let end = clean.length;
  while (end > 0 && clean.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return id;
  const slash = clean.lastIndexOf("/", end - 1);
  return slash >= 0 ? clean.slice(slash + 1, end) : clean.slice(0, end);
}

/** The tiles for `recents` (the row's value; anything but a string list is none), without the
 * background shown now: newest first, each once. `titles` names the pictures the picker knows and the
 * words for the shuffle, none and the modes; a folder is its name, any other picture its file name. */
export function recentTiles(
  recents: unknown,
  current: string,
  choices: readonly Titled[],
  words: Record<"shuffle" | "none" | "appearance" | "schedule", string>,
): RecentTile[] {
  if (!Array.isArray(recents)) return [];
  const seen = new Set<string>([current]);
  let choiceTitles: Map<string, string> | undefined;
  const tiles: RecentTile[] = [];
  for (let i = 0; i < recents.length; i += 1) {
    const id = recents[i];
    if (typeof id !== "string" || id === "" || seen.has(id)) continue;
    seen.add(id);
    const kind = recentKind(id);
    let title: string;
    if (kind === "folder") title = lastName(id);
    else if (kind === "shuffle") title = words.shuffle;
    else if (kind === "none") title = words.none;
    else if (kind === "mode") title = words[id as "appearance" | "schedule"];
    else {
      if (choices.length > 4) {
        if (!choiceTitles) {
          choiceTitles = new Map();
          for (let j = 0; j < choices.length; j += 1) {
            const choice = choices[j]!;
            if (!choiceTitles.has(choice.id)) choiceTitles.set(choice.id, choice.title);
          }
        }
        title = choiceTitles.get(id) ?? lastName(id);
      } else {
        let found: string | undefined;
        for (let j = 0; j < choices.length; j += 1) {
          if (choices[j]!.id === id) {
            found = choices[j]!.title;
            break;
          }
        }
        title = found ?? lastName(id);
      }
    }
    tiles.push({ id, kind, title });
  }
  return tiles;
}
