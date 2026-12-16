import { expect, test } from "bun:test";
import { WORKSPACE_CONTEXT } from "./workspaceContext";

test("Cmd-I lets cmux place a new terminal unless the person specifies a pane", () => {
  expect(WORKSPACE_CONTEXT).toContain("`cmux tab create terminal`");
  expect(WORKSPACE_CONTEXT).toContain("`cmux tab create terminal -- <argv…>`");
  expect(WORKSPACE_CONTEXT).toContain("`cmux pane <pane_…> run -- <argv…>`");
});
