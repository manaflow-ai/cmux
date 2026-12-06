// Rows only the first Cloud read are not drawn; the rows Cloud honours are (cloudBackendGates.ts, SettingRow.tsx).
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { SettingRow } = await import("./components/SettingRow");
const { rowsByKey, hostRowsByKey } = await import("./schema");
const { cloudV1Only } = await import("./cloudBackendGates");
const { filterRows } = await import("./search");

test("the rows only the first Cloud read are named; the ones Cloud honours are not", () => {
  for (const key of [
    "cloud.defaultImage",
    "cloud.turnCheckpoints",
    "cloud.addFolderLive",
    "cloud.autoCloud",
    "cloud.newWorkspacesInCloud",
    "cloud.newWorkspaceFolder",
    "cloud.agentsStartWithoutAsking",
    "cloud.agentMemory.follow",
  ])
    expect(cloudV1Only(key)).toBe(true);
  for (const key of ["cloud.useMyGitHubLogin", "cloud.defaultMachineSize"]) expect(cloudV1Only(key)).toBe(false);
  // The setting that once chose the Cloud is retired: no host row names it.
  expect(hostRowsByKey.has("cloud.backend")).toBe(false);
});

test("a first-Cloud-only row is never drawn; a shared row is", async () => {
  const only = rowsByKey.get("cloud.turnCheckpoints");
  expect(only).toBeDefined();
  const gone = await renderCard(<SettingRow row={only!} />);
  expect(gone.container.textContent).toBe("");
  gone.unmount();

  const shared = rowsByKey.get("cloud.useMyGitHubLogin");
  expect(shared).toBeDefined();
  const kept = await renderCard(<SettingRow row={shared!} />);
  expect(kept.container.textContent).not.toBe("");
  kept.unmount();
});

test("search never offers a row only the first Cloud read", () => {
  const found = (query: string) =>
    filterRows({ query, valueOf: () => undefined }).flatMap((group) => group.rows.map((row) => row.key));
  expect(found("checkpoints")).not.toContain("cloud.turnCheckpoints");
  expect(found("auto-place")).not.toContain("cloud.autoCloud");
  for (const key of found("cloud")) expect(cloudV1Only(key)).toBe(false);
  expect(found("new workspaces")).not.toContain("cloud.newWorkspacesInCloud");
  expect(found("without asking")).not.toContain("cloud.agentsStartWithoutAsking");
  expect(found("agent memory")).not.toContain("cloud.agentMemory.follow");
  // A row Cloud honours is still found.
  expect(found("github login")).toContain("cloud.useMyGitHubLogin");
});
