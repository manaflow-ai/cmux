import { afterEach, describe, expect, test } from "bun:test";
import {
  closeNativeRowPopup,
  nativeRowPopupSnapshot,
  parseNativeRowPopupFolded,
  receiveNativeRowPopup,
  resetNativeRowPopupForTests,
} from "../src/agent-session/acpmux/header/nativeRowPopup";
import {
  notePaneOpened,
  readTopRightLayout,
  recentPanes,
  resetRecentPanes,
} from "../src/agent-session/acpmux/header/topRightLayout";
import { deviceChats, resetDeviceChatsForTests, setDeviceChats } from "../src/agent-session/acpmux/newtab/deviceChats";
import { nowPlaying, setNowPlaying } from "../src/agent-session/acpmux/newtab/nowPlaying";
import { recentlyClosed, setRecentlyClosed } from "../src/agent-session/acpmux/newtab/recentlyClosed";
import {
  resetWarmNewTabForTests,
  seedWarmNewTab,
  warmNewTabSessions,
} from "../src/agent-session/acpmux/newtab/warmSnapshot";
import { hatDragEnd, hatDragHeight, setHatHeight } from "../src/agent-session/acpmux/subagents/trayResize";

afterEach(() => {
  setRecentlyClosed([]);
  resetDeviceChatsForTests();
  setNowPlaying(null);
  resetWarmNewTabForTests();
  resetNativeRowPopupForTests();
  resetRecentPanes();
  setHatHeight(undefined, false);
});

describe("Wave 130 120Hz perf regressions", () => {
  test("recentlyClosed, deviceChats, nowPlaying, and warmSnapshot parse without flatMap/spread churn", () => {
    setRecentlyClosed([
      { id: "1", kind: "agent", title: "Chat", detail: "main", icon: "spark", closedAt: 10 },
      { id: "2", kind: "invalid", title: "Drop" },
    ]);
    expect(recentlyClosed()).toEqual([
      { id: "1", kind: "agent", title: "Chat", detail: "main", icon: "spark", closedAt: 10, available: true },
    ]);

    setDeviceChats([{ key: "k1", harness: "claude", title: "Work", parent: "p0", updatedAt: 50 }, { key: "bad" }]);
    expect(deviceChats()).toEqual([{ key: "k1", harness: "claude", title: "Work", parent: "p0", updatedAt: 50 }]);

    setNowPlaying({
      title: "Track",
      artist: "Band",
      playing: true,
      position: 10,
      duration: 185,
      source: "  Spotify  ",
      artwork: "data:image/png;base64,AA",
      positionDate: 1000,
    });
    expect(nowPlaying()).toMatchObject({
      title: "Track",
      artist: "Band",
      playing: true,
      position: 10,
      duration: 185,
      source: "Spotify",
      artwork: "data:image/png;base64,AA",
    });

    seedWarmNewTab(JSON.stringify({ sessions: [{ sessionId: "s1" }, { bad: true }] }));
    expect(warmNewTabSessions()).toEqual([{ sessionId: "s1" } as never]);
  });

  test("nativeRowPopup and topRightLayout parse and update without .find/.filter churn", () => {
    expect(parseNativeRowPopupFolded(["a", "", 42, "b"]).length).toBe(2);
    const handled = receiveNativeRowPopup(
      { id: "more", popup: { x: 10, y: 20, width: 30, height: 40 }, folded: ["x"] },
      () => [{ tool: { id: "more", enabled: true, menu: [{ id: "m1", title: "One" }] } } as never],
    );
    expect(handled).toBe(true);
    expect(nativeRowPopupSnapshot()?.id).toBe("more");
    closeNativeRowPopup("escape");
    expect(nativeRowPopupSnapshot()).toBeNull();

    expect(readTopRightLayout("dock")).toBe("dock");
    expect(readTopRightLayout("bogus")).toBeUndefined();
    notePaneOpened("changes");
    notePaneOpened("files");
    expect(recentPanes()).toEqual(["files", "changes"]);
  });

  test("trayResize reuses rest/fold singletons and computes exact drag heights", () => {
    const frame = { start: 0, edges: [32, 64, 96], viewport: 600 };
    expect(hatDragHeight(frame, 30)).toBe(32);
    expect(hatDragEnd(frame, 1)).toBe(hatDragEnd(frame, 2));
    expect(hatDragEnd(frame, 5)).toBe(hatDragEnd(frame, 6));
    expect(hatDragEnd(frame, 64)).toEqual({ kind: "size", height: 64 });
    setHatHeight(120, false);
  });
});
