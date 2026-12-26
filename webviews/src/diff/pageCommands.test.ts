import { describe, expect, test } from "bun:test";
import { DIFF_PAGE_COMMAND_ACTIONS, runDiffPageCommand } from "./pageCommands";

describe("runDiffPageCommand", () => {
  test("maps shared find commands to diff viewer navigation actions", () => {
    const ran: string[] = [];
    for (const command of ["find", "findNext", "findPrevious", "hideFind", "focusSearch"]) {
      expect(runDiffPageCommand({ command }, (action) => (ran.push(action), true))).toBe(true);
    }
    expect(ran).toEqual([
      "diffViewerOpenFind",
      "diffViewerFindNext",
      "diffViewerFindPrevious",
      "diffViewerCloseFind",
      "diffViewerOpenFileSearch",
    ]);
    expect(DIFF_PAGE_COMMAND_ACTIONS.findNext).toBe("diffViewerFindNext");
    expect(DIFF_PAGE_COMMAND_ACTIONS.findPrevious).toBe("diffViewerFindPrevious");
    expect(DIFF_PAGE_COMMAND_ACTIONS.hideFind).toBe("diffViewerCloseFind");
  });

  test("returns false for unknown commands", () => {
    expect(runDiffPageCommand({ command: "unknownCommand" }, () => true)).toBe(false);
  });
});
