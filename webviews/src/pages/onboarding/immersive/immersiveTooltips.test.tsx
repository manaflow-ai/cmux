// The immersive onboarding's hints are ui/Tooltip, not native `title` attributes (check:surface-bypass
// title-attribute), and the controls that carried them keep their look and behavior: no element has a
// `title` left, each hint shows the same text on its control, each control keeps its class, name,
// action and keyboard use, and a button is ui/Button's `bare` one (the caller's class only).
import { afterAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";

const restore = installDom();
afterAll(restore);
const { ImmersiveOnboardingRoot } = await import("./ImmersiveOnboarding");
type ImmersivePayload = import("./ImmersiveOnboarding").ImmersivePayload;

function payload(overrides: Partial<ImmersivePayload> = {}): ImmersivePayload {
  return {
    immersive: true,
    surface: "overlay",
    stage: "agents",
    stageIndex: 2,
    isExpandingFromSplash: false,
    beat: 1,
    tourCounter: "1 of 4",
    tourTitle: "Agent Chat",
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: false,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 1200, height: 800 },
    memberName: "Ada",
    detectedAgentCount: 0,
    agentsLoaded: true,
    agents: [],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    workStyle: "gui",
    density: "cozy",
    densities: [{ id: "cozy", name: "Default" }],
    textSize: null,
    background: null,
    backgrounds: [
      { id: null, name: "None", preview: null },
      { id: "dunes", name: "Dunes", preview: "data:image/png;base64,AA==" },
    ],
    cues: [{ id: "hover", label: "Hover" }],
    // The Dev button and bar show only where dev tools are allowed (a development build).
    ...overrides,
  };
}

async function mount(state: ImmersivePayload) {
  const sent: Array<Record<string, unknown>> = [];
  const client = {
    call: async (op: string, params: unknown) => {
      if (op === "cmux.onboarding.immersive") sent.push(params as Record<string, unknown>);
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const root = document.createElement("div");
  document.body.append(root);
  const page = createRoot(root);
  await act(async () =>
    page.render(<ImmersiveOnboardingRoot client={client} initial={state} strings={createStrings(table, ["en"])} />),
  );
  const done = async () => {
    await act(async () => page.unmount());
    root.remove();
  };
  return { root, sent, done };
}

const text = (el: Element | null | undefined) => el?.textContent?.replace(/\s+/g, " ").trim() ?? "";

/** The one element matching `selector` whose text or aria-label is `label`. */
function control<T extends HTMLElement = HTMLButtonElement>(root: HTMLElement, selector: string, label: string): T {
  const found = [...root.querySelectorAll<T>(selector)].filter(
    (el) => el.getAttribute("aria-label") === label || text(el) === label,
  );
  expect(found.length).toBe(1);
  return found[0]!;
}

/** The hint `el` shows: focus it (ui/Tooltip opens on keyboard focus), read the open tooltip, blur it. */
async function hintOf(el: HTMLElement): Promise<string[]> {
  await act(async () => el.focus());
  const shown = [...document.querySelectorAll('[role="tooltip"]')].map((tip) => text(tip));
  await act(async () => el.blur());
  return shown;
}

/** A ui/Button `bare` button: native, type button, the caller's class only. */
function expectBare(el: HTMLButtonElement, className: string) {
  expect(el.tagName).toBe("BUTTON");
  expect(el.type).toBe("button");
  expect(el.className).toBe(className);
  for (const name of ["data-variant", "data-size", "data-icon", "data-danger"])
    expect(el.hasAttribute(name)).toBe(false);
}

async function expectSends(
  sent: Array<Record<string, unknown>>,
  el: HTMLElement,
  action: string,
  extra: Record<string, unknown> = {},
) {
  sent.length = 0;
  await act(async () => el.click());
  expect(sent).toEqual([{ action, ...extra }]);
}

describe("immersive onboarding hints are ui/Tooltip", () => {
  test("no native title is left on any stage", async () => {
    for (const state of [
      payload({ stageIndex: 3, stage: "permissions" }),
      payload({ stageIndex: 5, stage: "yours" }),
      payload({ stageIndex: 0, stage: "splash" }),
    ]) {
      const { root, done } = await mount(state);
      expect([...root.querySelectorAll("[title]")].map((el) => el.outerHTML.slice(0, 80))).toEqual([]);
      await done();
    }
  });

  test("make it yours: background tiles and the collapsible bar", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 5, stage: "yours" }));
    const tiles = [...root.querySelectorAll<HTMLButtonElement>("button.imm-bg-tile-btn")];
    expect(tiles.length).toBe(2);
    for (const tile of tiles) expectBare(tile, "imm-bg-tile-btn");
    expect(tiles.map((tile) => tile.getAttribute("data-active"))).toEqual(["true", "false"]);
    expect(await hintOf(tiles[0]!)).toContain("None");
    expect(await hintOf(tiles[1]!)).toContain("Dunes");
    await expectSends(sent, tiles[1]!, "setBackground", { value: "dunes" });

    expect(root.querySelector(".imm-yours-center-btn")).toBeNull();
    const collapse = control(root, "button.imm-yours-collapse-btn", "Collapse Make cmux yours");
    expectBare(collapse, "imm-yours-collapse-btn");
    expect(collapse.getAttribute("aria-expanded")).toBe("true");
    await act(async () => collapse.click());
    expect(collapse.getAttribute("aria-expanded")).toBe("false");
    expect(collapse.getAttribute("aria-label")).toBe("Expand Make cmux yours");
    await done();
  });
});
