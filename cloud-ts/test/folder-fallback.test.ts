import { expect, test } from "bun:test";
import { projectsInstead } from "../apps/cmux-bridge/src/folders.ts";
import { FolderError } from "../packages/client/src/folder.ts";
import { MoveError } from "../packages/client/src/move-git.ts";

// A chat started in a repository with a merge in progress failed with "the index has unmerged files;
// finish the merge first": the copy needs a git snapshot. The projection does not, so such a folder is
// projected like one over the caps.
test("a folder the copy cannot snapshot is projected, not refused", () => {
  expect(projectsInstead(new FolderError("too_big", "x"))).toBe(true);
  expect(projectsInstead(new MoveError("unmerged", "x"))).toBe(true);
  expect(projectsInstead(new MoveError("missing_objects", "x"))).toBe(true);
  expect(projectsInstead(new MoveError("git_failed", "x"))).toBe(true);
  // Not a folder at all, a pack that failed, or anything unknown still fails in its own words.
  expect(projectsInstead(new FolderError("not_a_folder", "x"))).toBe(false);
  expect(projectsInstead(new FolderError("pack_failed", "x"))).toBe(false);
  expect(projectsInstead(new Error("x"))).toBe(false);
});
