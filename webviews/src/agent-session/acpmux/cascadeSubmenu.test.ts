// The side lists' logic (cascadeSubmenu.ts): a pointer heading into a side list keeps it open over other rows, and an
// open list keeps its rows' order while statuses land (Leo, 2026-12-10: "there's a few weird layout shifts taht
// jitter it").
import { expect, test } from "bun:test";
import { SUBMENU_AIM_MAX_MS, aimsAt, keepOrder, keepsWaiting } from "./cascadeSubmenu";

// A side list to the right of the main list, from x 300 to 600, y 100 to 400.
const side = { left: 300, top: 100, right: 600, bottom: 400 };

test("a pointer moving right and down toward the side list aims at it", () => {
  expect(aimsAt({ x: 200, y: 120 }, { x: 220, y: 140 }, side)).toBe(true);
  // Straight across, and slanted up.
  expect(aimsAt({ x: 200, y: 250 }, { x: 230, y: 250 }, side)).toBe(true);
  expect(aimsAt({ x: 200, y: 380 }, { x: 220, y: 360 }, side)).toBe(true);
});

test("a pointer moving straight down the main list, or away, does not aim at it", () => {
  expect(aimsAt({ x: 200, y: 120 }, { x: 200, y: 160 }, side)).toBe(false);
  expect(aimsAt({ x: 200, y: 120 }, { x: 180, y: 130 }, side)).toBe(false);
  // Right, but steeper than the cone to the list's bottom corner: it is going to a row further down.
  expect(aimsAt({ x: 280, y: 120 }, { x: 285, y: 200 }, side)).toBe(false);
  // A pointer that did not move aims nowhere.
  expect(aimsAt({ x: 200, y: 120 }, { x: 200, y: 120 }, side)).toBe(false);
});

test("a list opening to the left (right-to-left) aims the same, mirrored", () => {
  const left = { left: 0, top: 100, right: 200, bottom: 400 };
  expect(aimsAt({ x: 300, y: 120 }, { x: 280, y: 140 }, left)).toBe(true);
  expect(aimsAt({ x: 300, y: 120 }, { x: 320, y: 140 }, left)).toBe(false);
});

test("an open list keeps its rows in place when a status reorders them", () => {
  const before = ["gpu-box", "studio", "laptop", "agents", "add"];
  // gpu-box redials: readyFirst would move it after studio and laptop.
  expect(keepOrder(before, ["studio", "laptop", "gpu-box", "agents", "add"])).toBe(before);
});

test("a machine joining goes after the row it follows, one leaving goes, and nothing else moves", () => {
  const before = ["gpu-box", "studio", "laptop", "agents", "add"];
  expect(keepOrder(before, ["studio", "new-mac", "gpu-box", "laptop", "agents", "add"])).toEqual([
    "gpu-box",
    "studio",
    "new-mac",
    "laptop",
    "agents",
    "add",
  ]);
  expect(keepOrder(before, ["gpu-box", "laptop", "agents", "add"])).toEqual(["gpu-box", "laptop", "agents", "add"]);
  // A row with nothing before it in the new list goes first.
  expect(keepOrder(["a", "b"], ["z", "a", "b"])).toEqual(["z", "a", "b"]);
});

test("the Unavailable group opening shows its rows under its row", () => {
  const before = ["gpu-box", "unavailable", "add"];
  expect(keepOrder(before, ["gpu-box", "unavailable", "lane-1", "lane-2", "add"])).toEqual([
    "gpu-box",
    "unavailable",
    "lane-1",
    "lane-2",
    "add",
  ]);
});

test("a close waits while the pointer heads in, and not once it stops, turns away, or took too long", () => {
  const heading = { from: { x: 200, y: 120 }, to: { x: 220, y: 140 }, at: 1000 };
  expect(keepsWaiting(1050, 800, heading, side)).toBe(true);
  // The pointer stopped: its last move is stale.
  expect(keepsWaiting(1500, 800, heading, side)).toBe(false);
  // It went down the main list instead.
  expect(keepsWaiting(1050, 800, { ...heading, to: { x: 200, y: 160 } }, side)).toBe(false);
  // A slow drift toward the list cannot hold it open for ever.
  expect(keepsWaiting(1050, 1050 - SUBMENU_AIM_MAX_MS, heading, side)).toBe(false);
  // No pointer move seen, or no list drawn: close.
  expect(keepsWaiting(1050, 800, undefined, side)).toBe(false);
  expect(keepsWaiting(1050, 800, heading, undefined)).toBe(false);
});
