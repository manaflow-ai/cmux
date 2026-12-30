// Lazy-loaded built-in tool mention PNG tiles (~89 kB base64 raw / ~67 kB gzip).
// Imported, not `new URL(..., import.meta.url)`: shipped pages inline each PNG as a data URL, and a
// classic (non-module) script cannot parse `import.meta`.
import browserUseTile from "./icons/browserUseTile.webp";
// computerUseTile.png stays beside computerUseTile.webp as the master source for
// scripts/cmux-next/generate-computer-use-icon.sh and ComputerUseAppIconTests.swift.
import computerUseTile from "./icons/computerUseTile.webp";
import { registerToolMentionTiles } from "./toolMentionTileStore";

/// Computer Use's tile (the midnight cursor): the composer's @computer-use and the setup window's head.
export const COMPUTER_USE_TILE: string = computerUseTile;

/// Browser Use's tile (Lucas's globe on the computer use tile: same navy, glow and gradient): the composer's @browser-use.
export const BROWSER_USE_TILE: string = browserUseTile;

registerToolMentionTiles({
  "computer-use": COMPUTER_USE_TILE,
  "browser-use": BROWSER_USE_TILE,
});
