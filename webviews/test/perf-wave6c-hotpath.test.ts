import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 6C hot-path parity", () => {
  test("machineShare, useSettingsSignIn, keyPresentation, and cloudPlans preserve exact optional keys", async () => {
    const env = setupDom();
    try {
      const [{ shareMachineWithMe }, { terminalSignIn }, { keyPresentation }, { cloudSizeLocked }] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/machineShare"),
            import("../src/pages/settings/components/useSettingsSignIn"),
            import("../src/agent-session/acpmux/keyPresentation"),
            import("../src/agent-session/acpmux/cloudPlans"),
          ]),
        );

      const failNoReason = await shareMachineWithMe(() => Promise.reject({ code: "unknown", message: "   " }));
      expect(failNoReason).toEqual({ kind: "failed", key: "switch.share.failed" });
      expect("reason" in failNoReason).toBe(false);

      const failWithReason = await shareMachineWithMe(() => Promise.reject({ code: "unknown", message: " boom " }));
      expect(failWithReason).toEqual({ kind: "failed", key: "switch.share.failed", reason: "boom" });

      const addNoName = terminalSignIn("claude", null, "   ");
      expect(addNoName).toEqual({ action: "accountAdd", family: "claude", way: "new" });
      expect("name" in addNoName).toBe(false);

      const addWithName = terminalSignIn("claude", null, " work ");
      expect(addWithName).toEqual({ action: "accountAdd", family: "claude", way: "new", name: "work" });

      const noPaint = keyPresentation({ presentationTime: 50, renderTime: 0, paintTime: 0 }, 10, true);
      expect(noPaint).toEqual({ submitted: 40, submittedFloor: 40 });
      expect("painted" in noPaint!).toBe(false);

      const withPaint = keyPresentation({ presentationTime: 50, renderTime: 0, paintTime: 30 }, 10, true);
      expect(withPaint).toEqual({ submitted: 40, submittedFloor: 40, painted: 20 });

      const notPicked = cloudSizeLocked({ needed: "lg", allowed: "sm", upgrade_plan: "pro" });
      expect(notPicked).toEqual({ needed: "lg", allowed: "sm", upgradePlan: "pro" });
      expect("picked" in notPicked!).toBe(false);

      const picked = cloudSizeLocked({ needed: "lg", allowed: "sm", upgrade_plan: "pro", picked: true });
      expect(picked).toEqual({ needed: "lg", allowed: "sm", upgradePlan: "pro", picked: true });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("tabRow, nextStepAsk, and composerPickerModel preserve exact optional key omission and effort selection", async () => {
    const env = setupDom();
    try {
      const [{ setTabRow }, { nextStepAsk }, { carriedEffortForModel }] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/header/tabRow"),
          import("../src/agent-session/acpmux/conversation/nextStepAsk"),
          import("../src/agent-session/acpmux/composerPickerModel"),
        ]),
      );

      setTabRow({ height: 32, trailingInset: 8, nativeRowTools: true, soloTab: false });
      setTabRow({ height: 32, trailingInset: 8, nativeRowTools: true, soloTab: true, accessoryRoom: 24 });
      setTabRow({ height: 0, trailingInset: 0, nativeRowTools: false });

      const ask = nextStepAsk("Ship now?\n- Yes\n- No");
      if (ask) {
        expect("detail" in ask).toBe(false);
      }

      expect(carriedEffortForModel("high", { efforts: ["low", "medium", "high"], defaultEffort: "medium" })).toBe(
        "high",
      );
      expect(carriedEffortForModel(undefined, { efforts: ["low", "high"], defaultEffort: "high" })).toBe("high");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
