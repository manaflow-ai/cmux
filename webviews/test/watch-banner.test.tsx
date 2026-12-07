// Leo 2026-12-07: "i dont want to see this strange set of options on teh top left. this doestn need to
// exist". The watched chat banner (Viewing ... session, Take Over, Continue in New Chat) is gone from
// every surface: no module renders it and its strings are not shipped. Runs everywhere; the browser
// lane (watched-chat-no-banner.test.ts) checks the real pane.
import { expect, test } from "bun:test";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { watchedApp } from "../src/agent-session/acpmux/watchBannerModel";

const acpmux = path.resolve(import.meta.dir, "../src/agent-session/acpmux");
const BANNER_KEYS = [
  "watch.banner",
  "watch.composer",
  "watch.composerBridged",
  "watch.continue",
  "watch.held",
  "watch.heldComposer",
  "watch.newChat",
  "watch.switchToChat",
  "watch.takeOver",
];

test("the watched chat banner does not exist", () => {
  expect(existsSync(path.join(acpmux, "WatchBanner.tsx"))).toBe(false);
  const body = readFileSync(path.join(acpmux, "pane/PaneBody.tsx"), "utf8");
  expect(body).not.toContain("WatchBanner");
});

test("its strings are not shipped", () => {
  const shipped = new Set(readdirSync(path.join(acpmux, "Localizable.xcstrings.d")));
  for (const key of BANNER_KEYS) expect(shipped.has(`${key}.xcstrings`)).toBe(false);
});

test("an unknown family is named as acpmux reports it", () => {
  expect(watchedApp("opencode")).toBe("opencode");
});
