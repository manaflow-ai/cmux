// Store + lazyChunk loader for the built-in tool mention WebP tiles (computerUseTile.webp,
// browserUseTile.webp). Kept out of pane.js's eager startup bundle because most pane opens
// never show a @computer-use/@browser-use badge, menu row, or Computer Use tool call.
import { useSyncExternalStore } from "react";
import { lazyChunk } from "../../lazyChunk";

export type ToolMentionTileId = "computer-use" | "browser-use";

type TileMap = Partial<Record<ToolMentionTileId, string>>;

const IGNORE = () => undefined;
let tiles: TileMap = {};
let loaded = false;
let tileLoad: Promise<TileMap> | undefined;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/** Registers the lazily loaded tool tile data URLs and wakes any mounted consumers. */
export function registerToolMentionTiles(next: Record<ToolMentionTileId, string>): void {
  const unchanged =
    loaded && tiles["computer-use"] === next["computer-use"] && tiles["browser-use"] === next["browser-use"];
  if (unchanged) return;
  tiles = { ...tiles, ...next };
  loaded = true;
  notifyListeners();
}

/** Returns the cached PNG data URL for a tool mention if the lazy tile chunk has loaded. */
export function getToolMentionTile(id: ToolMentionTileId): string | undefined {
  return tiles[id];
}

/** Loads the 89 kB tool mention PNG tiles on demand (or during test preload via loadLazyChunks). */
export const loadToolMentionTiles = lazyChunk((): Promise<TileMap> => {
  if (loaded) return Promise.resolve(tiles);
  if (!tileLoad) {
    tileLoad = import("./toolMentionTiles").then(
      () => tiles,
      (error: unknown) => {
        tileLoad = undefined;
        throw error;
      },
    );
  }
  return tileLoad;
});

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  if (!loaded) void loadToolMentionTiles().catch(IGNORE);
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

function snapshot(): TileMap {
  return tiles;
}

/** Subscribes to the lazy tool mention tiles, starting the chunk load on first mount. */
export function useToolMentionTiles(): TileMap {
  return useSyncExternalStore(subscribe, snapshot, snapshot);
}

/** Returns a single tool mention's PNG data URL once the lazy tile chunk has loaded. */
export function useToolMentionTile(id: ToolMentionTileId): string | undefined {
  return useToolMentionTiles()[id];
}
