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
  expect(labsGateOf("cloud.autoCloudEnroll")).toBe(LABS_AUTO_CLOUD);
  expect(labsGateOf("cloud.useMyGitHubLogin")).toBeUndefined();
});

test("an ungated Cloud row draws with the Labs flag off", async () => {
  const other = await renderCard(<SettingRow row={rowsByKey.get("cloud.useMyGitHubLogin")!} />);
  expect(other.container.textContent).not.toBe("");
  other.unmount();
});
