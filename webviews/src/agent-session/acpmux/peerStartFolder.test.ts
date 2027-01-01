import { expect, test } from "bun:test";
import { knownCheckout, machineStartFolder } from "./peerStartFolder";

// The bug: `/work/all` holds checkouts but is none; it was the first known folder on the machine, so a pick
// of the machine prefilled it and the machine refused the start.
test("a machine pick never prefills a folder the machine will refuse", () => {
  const chats = [{ cwd: "/work/all" }, { cwd: "/work/all/app", branch: "main" }];
  expect(machineStartFolder(["/work/all", "/work/all/app"], chats, true)).toBe("/work/all/app");
});

test("no known checkout on the machine means no folder", () => {
  expect(machineStartFolder(["/work/all"], [{ cwd: "/work/all" }], true)).toBeUndefined();
  expect(machineStartFolder([], [], true)).toBeUndefined();
});

test("a worktree counts as a checkout, and a trailing slash is the same folder", () => {
  expect(knownCheckout("/work/app-wt", [{ cwd: "/work/app-wt/", worktree: "/work/app-wt" }])).toBe(true);
  // acpmux's own name for the branch, as a list row carries it.
  expect(knownCheckout("/work/app", [{ cwd: "/work/app", gitBranch: "main" }])).toBe(true);
  expect(knownCheckout("/work/app", [{ cwd: "/work/other", branch: "main" }])).toBe(false);
});

test("this Mac and Cloud keep the first known folder", () => {
  expect(machineStartFolder(["/work/all", "/work/all/app"], [{ cwd: "/work/all" }], false)).toBe("/work/all");
});
