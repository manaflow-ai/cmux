// Appearance > Background shelf: presets until the person picks wallpapers, then their latest picks,
// with no tile moving under the pointer.
import { describe, expect, test } from "bun:test";
import { isPickedPicture, MAX_REMEMBERED, rememberPick, shelfMiddle } from "./recentWallpapers";

const PRESETS = ["sonoma", "dresden", "starry"];

describe("recent wallpapers on the Background shelf", () => {
  test("the presets show before any pick", () => {
    expect(shelfMiddle([], PRESETS)).toEqual(PRESETS);
  });

  test("a pick from the gallery goes first and the last preset drops off", () => {
    const recents = rememberPick([], PRESETS, "forest");
    expect(recents).toEqual(["forest"]);
    expect(shelfMiddle(recents, PRESETS)).toEqual(["forest", "sonoma", "dresden"]);
  });

  test("three picks replace every preset, newest first", () => {
    let recents: readonly string[] = [];
    for (const id of ["a", "b", "c"]) recents = rememberPick(recents, PRESETS, id);
    expect(shelfMiddle(recents, PRESETS)).toEqual(["c", "b", "a"]);
  });

  test("a pick already on the shelf does not move it", () => {
    const recents = ["forest"];
    expect(rememberPick(recents, PRESETS, "dresden")).toBe(recents);
    expect(rememberPick(recents, PRESETS, "forest")).toBe(recents);
  });

  test("a pick that fell off the shelf comes back first", () => {
    const recents = ["c", "b", "a"];
    expect(rememberPick(recents, PRESETS, "a")).toBe(recents);
    const next = rememberPick(["d", "c", "b", "a"], PRESETS, "a");
    expect(next).toEqual(["a", "d", "c", "b"]);
  });

  test("None, Desktop, modes and shuffles are no picks", () => {
    for (const id of ["none", "desktop", "daily", "appearance", "schedule", "folder:/Users/me/Pictures"]) {
      expect(isPickedPicture(id)).toBe(false);
      expect(rememberPick([], PRESETS, id)).toEqual([]);
    }
    expect(isPickedPicture("file:/Users/me/Pictures/a.jpg")).toBe(true);
  });

  test("ids with no tile stay remembered but leave their slot to the next pick", () => {
    const canShow = (id: string) => id !== "gone";
    const recents = ["gone", "forest"];
    expect(shelfMiddle(recents.filter(canShow), PRESETS)).toEqual(["forest", "sonoma", "dresden"]);
    expect(rememberPick(recents, PRESETS, "gone", canShow)).toBe(recents);
  });

  test("the list keeps at most MAX_REMEMBERED picks", () => {
    let recents: readonly string[] = [];
    for (let i = 0; i < MAX_REMEMBERED + 4; i++) recents = rememberPick(recents, PRESETS, `art-${i}`);
    expect(recents.length).toBe(MAX_REMEMBERED);
    expect(recents[0]).toBe(`art-${MAX_REMEMBERED + 3}`);
  });
});
