// l10n-allow-file: test fixture onboarding strings, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";

const restore = installDom();
let reduceMotion = false;
Object.defineProperty(window, "matchMedia", {
  configurable: true,
  value: (query: string) => ({
    get matches() {
      return reduceMotion && query.includes("prefers-reduced-motion");
    },
    media: query,
    onchange: null,
    addEventListener() {},
    removeEventListener() {},
    addListener() {},
    removeListener() {},
    dispatchEvent() {
      return false;
    },
  }),
});
afterAll(restore);

const { ImmersiveOnboardingRoot } = await import("./ImmersiveOnboarding");
type ImmersivePayload = import("./ImmersiveOnboarding").ImmersivePayload;

let root: Root | null = null;
let host: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function makePayload(overrides: Partial<ImmersivePayload> = {}): ImmersivePayload {
  return {
    immersive: true,
    surface: "overlay",
    stage: "personalize",
    stageIndex: 3,
    isExpandingFromSplash: false,
    beat: 1,
    tourCounter: "1 of 4",
    tourTitle: "Agent Chat",
    tourSubtitle: "Talk to your agents",
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: false,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 1200, height: 800 },
    memberName: "Ada",
    detectedAgentCount: 2,
    agentsLoaded: true,
    agents: [{ id: "claude", name: "Claude", installed: true, signedIn: false }],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    workStyle: "gui",
    density: "cozy",
    densities: [{ id: "cozy", name: "Default" }],
    textSize: null,
    background: null,
    backgrounds: [{ id: null, name: "None", preview: null }],
    cues: [{ id: "hover", label: "Hover" }],
    ...overrides,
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

describe("ImmersiveOnboarding keyboard guards", () => {
  test("Personalize stage ignores IME, modified, repeat, and defaultPrevented Escape; toggles on plain Escape", async () => {
    const sent: Array<Record<string, unknown>> = [];
    const client = {
      call: async (op: string, params: unknown) => {
        if (op === "cmux.onboarding.immersive") sent.push(params as Record<string, unknown>);
        return {} as never;
      },
      subscribe: async () => () => {},
      handle: () => () => {},
    };
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
    await act(async () => {
      root?.render(
        <ImmersiveOnboardingRoot
          client={client}
          initial={makePayload({ stage: "personalize", stageIndex: 5 })}
          strings={createStrings(table, ["en"])}
        />,
      );
    });
    sent.length = 0;

    const prevented = keyEvent("Escape");
    prevented.preventDefault();
    await act(async () => {
      window.dispatchEvent(prevented);
    });

    for (const init of [
      { isComposing: true },
      { keyCode: 229 },
      { repeat: true },
      { metaKey: true },
      { ctrlKey: true },
      { altKey: true },
      { shiftKey: true },
    ]) {
      const event = keyEvent("Escape", init);
      await act(async () => {
        window.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(sent.filter((m) => m.action === "setPersonalizePreviewOpen")).toEqual([]);

    const plainEsc = keyEvent("Escape");
    await act(async () => {
      window.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(sent.some((m) => m.action === "setPersonalizePreviewOpen")).toBe(true);
  });

  test("Finale stage ignores IME, Shift+Enter, repeat, and defaultPrevented Enter; launches on plain Enter", async () => {
    reduceMotion = true;
    try {
      const sent: Array<Record<string, unknown>> = [];
      const client = {
        call: async (op: string, params: unknown) => {
          if (op === "cmux.onboarding.immersive") sent.push(params as Record<string, unknown>);
          return {} as never;
        },
        subscribe: async () => () => {},
        handle: () => () => {},
      };
      host = document.createElement("div");
      document.body.append(host);
      root = createRoot(host);
      await act(async () => {
        root?.render(
          <ImmersiveOnboardingRoot
            client={client}
            initial={makePayload({ stage: "finale", stageIndex: 6 })}
            strings={createStrings(table, ["en"])}
          />,
        );
      });
      sent.length = 0;

      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      await act(async () => {
        window.dispatchEvent(prevented);
      });
      expect(host.querySelector(".imm-finale")?.getAttribute("data-launching")).toBe("false");
      expect(sent.some((m) => m.action === "finish")).toBe(false);

      for (const init of [
        { isComposing: true },
        { keyCode: 229 },
        { repeat: true },
        { shiftKey: true },
        { metaKey: true },
        { ctrlKey: true },
        { altKey: true },
      ]) {
        const event = keyEvent("Enter", init);
        await act(async () => {
          window.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
        expect(host.querySelector(".imm-finale")?.getAttribute("data-launching")).toBe("false");
        expect(sent.some((m) => m.action === "finish")).toBe(false);
      }

      const plainEnter = keyEvent("Enter");
      await act(async () => {
        window.dispatchEvent(plainEnter);
      });
      expect(plainEnter.defaultPrevented).toBe(true);
      expect(sent.some((m) => m.action === "finish")).toBe(true);
    } finally {
      reduceMotion = false;
    }
  });
});
