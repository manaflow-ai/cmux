import { expect, test } from "bun:test";
import { WORKSPACE_CONTEXT } from "./workspaceContext";

test("Cmd-I lets cmux place a new terminal unless the person specifies a pane", () => {
  expect(WORKSPACE_CONTEXT).toContain("`cmux tab create terminal`");
  expect(WORKSPACE_CONTEXT).toContain("`cmux tab create terminal -- <argv…>`");
  expect(WORKSPACE_CONTEXT).toContain("`cmux pane <pane_…> run -- <argv…>`");
});

test("Cmd-I scopes the pane tree to the chat workspace and looks up browser URLs separately", () => {
  expect(WORKSPACE_CONTEXT).toContain("`cmux workspace list --id <ws_…> --tree --json`");
  expect(WORKSPACE_CONTEXT).not.toContain("`cmux workspace <ws_…> show --json`");
  expect(WORKSPACE_CONTEXT).toContain("`content_id`");
  expect(WORKSPACE_CONTEXT).toContain("`cmux browser <browser_…> show --json`");
});
