// The update-one bench (bench/update-one.bench.ts, perf-cron.py's web-ui-scale part) waits for one
// element per surface before it measures. From 2026-11-23 its home surface waited for the home
// lists' inbox (`.acpmux-home-inbox`), which a new chat stopped drawing that day (#50569: the plain
// new chat is the only one), so every run timed out after 60 s and the part stored no row. Each
// surface's selector has to match what the pane draws for it.
import { expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import { UPDATE_ONE_READY } from "../bench/updateOneSurfaces";
import { importWithDom } from "./support/importWithDom";

const { EmptyState } = await importWithDom(() => import("../src/agent-session/acpmux/EmptyState"));

const webviews = path.resolve(import.meta.dir, "..");
const read = (file: string) => fs.readFileSync(path.join(webviews, file), "utf8");

test("the home surface waits for what a new chat draws", () => {
  // The pane's empty state for a chat with no turns is EmptyState, and nothing else.
  expect(read("src/agent-session/acpmux/pane/PaneBody.tsx")).toContain("<EmptyState");
  const { document } = new JSDOM(`<main>${renderToStaticMarkup(createElement(EmptyState, {}))}</main>`).window;
  expect(document.querySelector(UPDATE_ONE_READY.home)).not.toBeNull();
});

test("the chat surface waits for a transcript scroller the pane draws", () => {
  const name = /^\.([\w-]+)$/.exec(UPDATE_ONE_READY.chat)?.[1];
  expect(name).toBeDefined();
  const drawn = new RegExp(`className="[^"]*\\b${name}\\b`);
  const dir = "src/agent-session/acpmux/conversation";
  const drawers = fs
    .readdirSync(path.join(webviews, dir))
    .filter((file) => file.endsWith(".tsx") && !/\.(test|gallery)\.tsx$/.test(file))
    .filter((file) => drawn.test(read(`${dir}/${file}`)));
  expect(drawers).not.toEqual([]);
});

test("the bench waits only for these selectors", () => {
  const source = read("bench/update-one.bench.ts");
  // Every element wait in the bench goes through UPDATE_ONE_READY: no selector of its own to go stale.
  const own = [...source.matchAll(/\.locator\(\s*(["'`])/g)];
  expect(own).toEqual([]);
  expect(source).toContain("UPDATE_ONE_READY[surface]");
});
