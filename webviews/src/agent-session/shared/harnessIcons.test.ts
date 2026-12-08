// l10n-allow-file: test fixtures.
import { expect, test } from "bun:test";
import { harnessIcon, rememberHarnessIcons } from "./harnessIcons";

// acpmux makes a monogram of a profile with no icon: "CV" for cmux's Cloud bridge ("Cloud V2"). It showed on the
// model chip, the picker's tab and the account's corner of a Cloud v2 chat (2026-12-05).
test("the Cloud bridge's monogram is never kept, another harness's is", () => {
  rememberHarnessIcons([
    { id: "cloud-v2", iconSpec: { kind: "monogram", text: "CV", hue: 200 } as never },
    { id: "my-agent", iconSpec: { kind: "monogram", text: "MA", hue: 20 } as never },
  ]);
  expect(harnessIcon("cloud-v2")).toBeUndefined();
  expect(harnessIcon("my-agent")).toBeDefined();
});
