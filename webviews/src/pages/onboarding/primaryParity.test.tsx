// Return and a click on the footer's primary do the same thing on every onboarding step: the same op
// with the same params. The first-run probe (onboarding-new-person, 2026-11-29) saw Continue's click
// do nothing while Return moved on; a step whose click and Return part ways fails here by name.
import { afterAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../settings/testDom";
import table from "./generated/strings.json";
import type { OnboardingState } from "./ops";
import { importWithDom } from "../../../test/support/importWithDom";

const { createStrings } = await importWithDom(() => import("../shared/i18n"));
const { agentsState, computerUseState, importState, makeItYoursState } = await importWithDom(
  () => import("./fixtures"),
);
const { OnboardingPage } = await importWithDom(() => import("./Onboarding"));
const { OnboardingStore } = await importWithDom(() => import("./store"));

const restore = installDom();
afterAll(restore);
const strings = createStrings(table, ["en"]);

type Call = { op: string; params: unknown };

async function run(state: OnboardingState, press: (root: HTMLElement) => void): Promise<Call[]> {
  const calls: Call[] = [];
  const client = {
    call: async (op: string, params: unknown) => {
      calls.push({ op, params: params ?? {} });
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const store = new OnboardingStore(client, state);
  const root = document.createElement("div");
  document.body.append(root);
  const page = createRoot(root);
  await act(async () => page.render(<OnboardingPage store={store} strings={strings} />));
  calls.length = 0;
  await act(async () => press(root));
  await act(async () => page.unmount());
  root.remove();
  return calls;
}

/** The footer's primary: the Return button, Scaffold's or Computer Use's own. */
function primary(root: HTMLElement): HTMLButtonElement | null {
  return root.querySelector<HTMLButtonElement>(
    ".onb-footer button[data-primary], .onb-cu-footer button[data-primary-control]",
  );
}

const enter = () =>
  window.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));

const STEPS: [string, () => OnboardingState][] = [
  ["agents", () => agentsState("mixed")],
  ["agents, none found", () => agentsState("none")],
  ["import, ready", () => importState("ready")],
  ["import, finished", () => importState("finished")],
  ["import, no browsers", () => importState("noBrowsers")],
  ["computer use, all granted", () => computerUseState("allGranted")],
  ["computer use, finished", () => computerUseState("finished")],
  ["make it yours (the default single screen)", () => makeItYoursState("fresh")],
  ["make it yours, intro walk", () => makeItYoursState("fresh", { introWalk: true })],
];

describe("onboarding: a click on the primary is Return", () => {
  for (const [name, state] of STEPS) {
    test(name, async () => {
      let enabled = false;
      const clicked = await run(state(), (root) => {
        const button = primary(root);
        enabled = button != null && !button.disabled;
        button?.click();
      });
      const returned = await run(state(), enter);
      if (!enabled) {
        // No primary to click: Return does nothing either.
        expect(returned).toEqual([]);
        return;
      }
      expect(clicked).toEqual(returned);
    });
  }
});
