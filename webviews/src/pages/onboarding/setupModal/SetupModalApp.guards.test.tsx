import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import type { PageClient } from "../../shared/pageClient";
import { computerUseState, importState, makeItYoursState } from "../fixtures";
import { SetupModalApp } from "./SetupModalApp";
import type { SetupModalPayload } from "./types";

afterAll(installDom());

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function fixture(): SetupModalPayload {
  return {
    setupModal: true,
    safariHelperAvailable: true,
    tracksBackdropEdits: true,
    upgradingClassic: false,
    canSwitchToClassic: false,
    switchingToClassic: false,
    classicRestoreProgress: null,
    step: "workStyle",
    completedSteps: [],
    completedCount: 0,
    totalSteps: 5,
    isPeekingWorkspace: false,
    launchAtLogin: false,
    mobileQRURL: "",
    mobileQRDataURI: null,
    chromeStyle: "flat",
    textSize: null,
    importer: importState().importer!,
    computerUse: computerUseState().computerUse!,
    makeItYours: makeItYoursState("fresh").makeItYours!,
  };
}

test("SetupModalApp ignores keyCode 229, modified Escape, and Shift+Enter; handles plain Escape and Enter", async () => {
  const calls: string[] = [];
  const client: PageClient = {
    call: async (op) => {
      calls.push(op);
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  try {
    await act(async () =>
      root.render(<SetupModalApp initial={fixture()} client={client} strings={createStrings(table, ["en"])} />),
    );
    calls.length = 0;

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      window.dispatchEvent(keyEvent("Escape", { altKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      window.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(calls).toEqual([]);

    await act(async () => {
      window.dispatchEvent(keyEvent("Enter"));
      window.dispatchEvent(keyEvent("Escape"));
    });
    expect(calls).toEqual(["cmux.onboarding.setup.next", "cmux.onboarding.setup.close"]);
  } finally {
    await act(async () => root.unmount());
    host.remove();
  }
});
