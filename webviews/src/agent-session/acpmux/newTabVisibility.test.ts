import { expect, test } from "bun:test";
import { shouldShowNewTab } from "./newTabVisibility";

const settled = {
  hasNewTab: true,
  hasSandboxView: false,
  sandboxDraftMoved: false,
  cloudLeftPage: undefined,
  newTabGeneration: 1,
  newTabStartPage: 0,
  sessionSelectionState: "settled",
  sessionId: "target-session",
  rowCount: 0,
  deferredSwitch: false,
  handshaken: true,
  hostError: undefined,
};

test("a deferred switch keeps New Tab mounted after the target session appears", () => {
  expect(shouldShowNewTab({ ...settled, deferredSwitch: true })).toBe(true);
});

test("a settled session without a deferred switch leaves New Tab", () => {
  expect(shouldShowNewTab(settled)).toBe(false);
});
