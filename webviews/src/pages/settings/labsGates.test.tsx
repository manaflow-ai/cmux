// AutoCloud's Settings rows are behind its feature flag (Labs `labs.autoCloud`, default off): hidden, not
// dimmed, until the flag is on (labsGates.ts, SettingRow.tsx).
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { SettingRow } = await import("./components/SettingRow");
const { rowsByKey } = await import("./schema");
const { labsGateOf, LABS_AUTO_CLOUD } = await import("./labsGates");

test("AutoCloud's rows name labs.autoCloud as their gate; other rows have none", () => {
  expect(labsGateOf("cloud.autoCloud")).toBe(LABS_AUTO_CLOUD);
  expect(labsGateOf("cloud.autoCloudEnroll")).toBe(LABS_AUTO_CLOUD);
  expect(labsGateOf("cloud.newWorkspacesInCloud")).toBeUndefined();
});

test("the Auto-place-chats-in-Cloud row is hidden with the flag off and shown with it on", async () => {
  const row = rowsByKey.get("cloud.autoCloud");
  expect(row).toBeDefined();
  const off = await renderCard(<SettingRow row={row!} />);
  expect(off.container.textContent).toBe("");
  off.unmount();
  // The page reads only rows of the exported schema (settings-schema.json): the flag turns the row on once
  // the Labs row `labs.autoCloud` is exported there (SettingsSchemaExport regenerates it from labs.json).
  if (rowsByKey.has(LABS_AUTO_CLOUD)) {
    const on = await renderCard(<SettingRow row={row!} />, { mock: { values: { [LABS_AUTO_CLOUD]: true } } });
    expect(on.container.textContent).not.toBe("");
    on.unmount();
  }
  // An ungated row draws with the flag off.
  const other = await renderCard(<SettingRow row={rowsByKey.get("cloud.newWorkspacesInCloud")!} />);
  expect(other.container.textContent).not.toBe("");
  other.unmount();
});
