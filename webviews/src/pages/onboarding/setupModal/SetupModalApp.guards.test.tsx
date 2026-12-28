// l10n-allow-file: test fixture onboarding payload, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import table from "../generated/strings.json";
import { computerUseState, importState, makeItYoursState } from "../fixtures";
import { SetupModalApp } from "./SetupModalApp";
import type { SetupModalPayload } from "./types";

afterAll(installDom());

let root: Root | null = null;
let host: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function makeInitial(upgradingClassic = false): SetupModalPayload {
  return {
    setupModal: true,
    safariHelperAvailable: true,
    tracksBackdropEdits: true,
    upgradingClassic,
    canSwitchToClassic: true,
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

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  host?.remove();
  host = null;
  await settleReact();
});

describe("SetupModalApp keyboard guards", () => {
  test("ignores IME/modified Escape and Shift+Enter on window, and does not swallow modified Enter/Space on ClassicSwitchButton", async () => {
    const calls: string[] = [];
    const client: PageClient = {
      call: async (op) => {
        calls.push(op);
        return {} as never;
      },
      subscribe: async () => () => {},
      handle: () => () => {},
    };

    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
    await act(async () => {
      root?.render(<SetupModalApp strings={createStrings(table, ["en"])} client={client} initial={makeInitial()} />);
    });

    // Guarded Escape and Enter on window must not close or advance.
    for (const init of [
      { isComposing: true },
      { keyCode: 229 },
      { metaKey: true },
      { ctrlKey: true },
      { altKey: true },
      { shiftKey: true },
    ]) {
      const esc = keyEvent("Escape", init);
      await act(async () => {
        window.dispatchEvent(esc);
      });
      expect(esc.defaultPrevented).toBe(false);
    }
    for (const init of [{ isComposing: true }, { keyCode: 229 }, { shiftKey: true }, { metaKey: true }]) {
      const enter = keyEvent("Enter", init);
      await act(async () => {
        window.dispatchEvent(enter);
      });
      expect(enter.defaultPrevented).toBe(false);
    }
    expect(calls).toEqual([]);

    // Plain Escape closes the setup modal.
    const plainEsc = keyEvent("Escape");
    await act(async () => {
      window.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(calls).toEqual(["cmux.onboarding.setup.close"]);
  });

  test("ClassicSwitchButton does not swallow modified or IME Enter/Space keys", async () => {
    const client: PageClient = {
      call: async () => ({}) as never,
      subscribe: async () => () => {},
      handle: () => () => {},
    };

    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
    await act(async () => {
      root?.render(
        <SetupModalApp strings={createStrings(table, ["en"])} client={client} initial={makeInitial(true)} />,
      );
    });

    const classicBtn = host.querySelector<HTMLButtonElement>(".sm-classic-switch")!;
    expect(classicBtn).toBeTruthy();
    for (const key of ["Enter", " "]) {
      for (const init of [
        { metaKey: true },
        { ctrlKey: true },
        { altKey: true },
        { shiftKey: true },
        { isComposing: true },
        { keyCode: 229 },
      ]) {
        const event = keyEvent(key, init);
        await act(async () => {
          classicBtn.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
      }
    }

    const plainEnter = keyEvent("Enter");
    await act(async () => {
      classicBtn.dispatchEvent(plainEnter);
    });
    expect(plainEnter.defaultPrevented).toBe(true);
  });
});
