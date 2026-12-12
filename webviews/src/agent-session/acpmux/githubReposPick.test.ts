import { expect, test } from "bun:test";
import { cloneFolderPickKept } from "./githubRepos";

test("a chat with no session takes a picked repository, on Cloud or not", () => {
  expect(cloneFolderPickKept(true, true, true)).toBe(true);
  expect(cloneFolderPickKept(true, true, false)).toBe(true);
});

test("an empty chat whose session already opened takes it while Cloud is picked", () => {
  // Before, the pick was dropped here: the chip kept the session's folder and the Cloud start copied that folder.
  expect(cloneFolderPickKept(false, true, true)).toBe(true);
  expect(cloneFolderPickKept(false, true, false)).toBe(false);
});

test("a chat that has prompts keeps its own folder", () => {
  expect(cloneFolderPickKept(false, false, true)).toBe(false);
});
