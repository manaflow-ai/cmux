// With Cloud v2 the Cloud (`cloud.backend: v2`), rows only the first Cloud reads are not drawn; the rows Cloud
// v2 honours, and every row while the first Cloud is the Cloud, are (cloudBackendGates.ts, SettingRow.tsx).
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { SettingRow } = await import("./components/SettingRow");
const { rowsByKey, hostRowsByKey } = await import("./schema");
const { CLOUD_BACKEND, CLOUD_BACKEND_V2, cloudV1Only } = await import("./cloudBackendGates");

test("the rows only the first Cloud reads are named; the ones Cloud v2 honours are not", () => {
  for (const key of ["cloud.defaultImage", "cloud.turnCheckpoints", "cloud.addFolderLive", "cloud.autoCloud"])
    expect(cloudV1Only(key)).toBe(true);
  for (const key of ["cloud.useMyGitHubLogin", "cloud.defaultMachineSize", "cloud.newWorkspacesInCloud"])
    expect(cloudV1Only(key)).toBe(false);
  // The setting the gate reads is one the host knows.
  expect(hostRowsByKey.has(CLOUD_BACKEND)).toBe(true);
});

test("a first-Cloud-only row draws on the first Cloud and is gone on Cloud v2; a shared row stays", async () => {
  const v2 = { mock: { values: { [CLOUD_BACKEND]: CLOUD_BACKEND_V2 } } };
  const only = rowsByKey.get("cloud.turnCheckpoints");
  expect(only).toBeDefined();
  const first = await renderCard(<SettingRow row={only!} />);
  expect(first.container.textContent).not.toBe("");
  first.unmount();
  const second = await renderCard(<SettingRow row={only!} />, v2);
  expect(second.container.textContent).toBe("");
  second.unmount();

  const shared = rowsByKey.get("cloud.useMyGitHubLogin");
  expect(shared).toBeDefined();
  const kept = await renderCard(<SettingRow row={shared!} />, v2);
  expect(kept.container.textContent).not.toBe("");
  kept.unmount();
});
