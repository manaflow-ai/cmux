// The immersive onboarding's hints are ui/Tooltip, not native `title` attributes (check:surface-bypass
// title-attribute), and the controls that carried them keep their look and behavior: no element has a
// `title` left, each hint shows the same text on its control, each control keeps its class, name,
// action and keyboard use, and a button is ui/Button's `bare` one (the caller's class only).
import { afterAll, describe, expect, test } from "bun:test";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../../settings/testDom";

const restore = installDom();
afterAll(restore);
const { ImmersiveOnboardingRoot } = await import("./ImmersiveOnboarding");
type ImmersivePayload = import("./ImmersiveOnboarding").ImmersivePayload;

/** The Dev toggle shows in DEBUG app builds only (cmux#75612 adds `devTools`); spread, so the payload type
 * checks with and without the field. */
const DEV_TOOLS = { devTools: true };

function payload(overrides: Partial<ImmersivePayload> = {}): ImmersivePayload {
  return {
    ...DEV_TOOLS,
    immersive: true,
    surface: "overlay",
    stage: "agents",
    stageIndex: 2,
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
    showDevBar: true,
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

/** The splash scrubber's time readout, and how it writes `ms`. */
const readout = (root: HTMLElement) => text(root.querySelector(".imm-bb-scrubber-time"));
const clock = (ms: number) => `${String(ms).padStart(4, "0")}ms`;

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

  test("dev bar: Replay, Reset and the close button", async () => {
    const { root, sent, done } = await mount(payload());
    const replay = control(root, "button", "Replay");
    expectBare(replay, "imm-dev-action");
    await expectSends(sent, replay, "replay");
    const reset = control(root, "button", "Reset");
    expectBare(reset, "imm-dev-action");
    expect(reset.getAttribute("data-tone")).toBe("warn");
    expect(await hintOf(reset)).toContain("Clean up all demo workspaces and reset to Splash");
    await expectSends(sent, reset, "resetDemo");
    const close = control(root, "button", "Hide Dev bar");
    expectBare(close, "imm-dev-close");
    expect(text(close)).toBe("×");
    expect(await hintOf(close)).toContain("Hide Dev bar (Cmd+Opt+D)");
    await expectSends(sent, close, "toggleDevBar");
    await done();
  });

  test("make it yours: background tiles and the handle", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 5, stage: "yours", showDevBar: false }));
    const tiles = [...root.querySelectorAll<HTMLButtonElement>("button.imm-bg-tile-btn")];
    expect(tiles.length).toBe(2);
    for (const tile of tiles) expectBare(tile, "imm-bg-tile-btn");
    expect(tiles.map((tile) => tile.getAttribute("data-active"))).toEqual(["true", "false"]);
    expect(await hintOf(tiles[0]!)).toContain("None");
    expect(await hintOf(tiles[1]!)).toContain("Dunes");
    await expectSends(sent, tiles[1]!, "setBackground", { value: "dunes" });

    const handle = control<HTMLDivElement>(root, ".imm-yours-handle", "Hide Make cmux yours");
    expect(handle.tagName).toBe("DIV");
    expect(handle.getAttribute("role")).toBe("button");
    expect(handle.tabIndex).toBe(0);
    expect(handle.getAttribute("aria-expanded")).toBe("true");
    expect(await hintOf(handle)).toContain("Click to hide & preview cmux · Drag to move");
    // Enter still toggles the panel from the keyboard.
    await act(async () => {
      handle.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
    expect(handle.getAttribute("aria-expanded")).toBe("false");
    expect(handle.getAttribute("aria-label")).toBe("Open Make cmux yours");
    expect(await hintOf(handle)).toContain("Click to open Make cmux yours · Drag to move");
    await done();
  });

  test("make it yours: Recenter shows once the panel is dragged, and puts it back", async () => {
    // jsdom has no pointer capture; the drag calls it on the handle.
    const proto = window.HTMLElement.prototype as unknown as Record<string, unknown>;
    const saved = { set: proto.setPointerCapture, release: proto.releasePointerCapture };
    proto.setPointerCapture = () => {};
    proto.releasePointerCapture = () => {};
    const { root, done } = await mount(payload({ stageIndex: 5, stage: "yours", showDevBar: false }));
    const handle = control<HTMLDivElement>(root, ".imm-yours-handle", "Hide Make cmux yours");
    expect(root.querySelector(".imm-yours-center-btn")).toBeNull();
    const pointer = (type: string, clientX: number) =>
      handle.dispatchEvent(
        new window.PointerEvent(type, {
          bubbles: true,
          cancelable: true,
          button: 0,
          pointerId: 1,
          clientX,
          clientY: 0,
        }),
      );
    await act(async () => {
      pointer("pointerdown", 100);
      pointer("pointermove", 200);
      pointer("pointerup", 200);
    });
    const recenter = control(root, "button.imm-yours-center-btn", "Recenter panel");
    expectBare(recenter, "imm-yours-center-btn");
    expect(await hintOf(recenter)).toContain("Recenter panel");
    await act(async () => recenter.click());
    expect(root.querySelector(".imm-yours-center-btn")).toBeNull();
    await done();
    proto.setPointerCapture = saved.set;
    proto.releasePointerCapture = saved.release;
  });

  test("splash scrubber: transport buttons, markers and close", async () => {
    const { root, done } = await mount(payload({ stageIndex: 0, stage: "splash" }));
    const transport: Array<[string, string]> = [
      ["Pause", "Pause (Space)"],
      ["Replay", "Replay from 0ms"],
      ["Step back 1 frame", "Step back 1 frame (-16ms)"],
      ["Step forward 1 frame", "Step forward 1 frame (+16ms)"],
      ["Hide scrubber", "Hide scrubber"],
    ];
    for (const [name, hint] of transport) {
      const el = control(root, "button.imm-bb-scrubber-btn", name);
      expectBare(el, "imm-bb-scrubber-btn");
      expect(await hintOf(el)).toContain(hint);
    }
    const play = control(root, "button.imm-bb-scrubber-btn", "Pause");
    expect(text(play)).toBe("⏸");
    await act(async () => play.click());
    const paused = control(root, "button.imm-bb-scrubber-btn", "Play");
    expect(text(paused)).toBe("▶");
    // A press closes a control's tooltip and keeps it shut until focus leaves the control (Base UI), as a
    // click hides a title tooltip: focus it once and leave, then its hint shows again.
    await act(async () => paused.focus());
    await act(async () => paused.blur());
    expect(await hintOf(paused)).toContain("Play (Space)");

    const marks = [...root.querySelectorAll<HTMLButtonElement>("button.imm-bb-scrubber-mark")];
    expect(marks.length).toBeGreaterThan(0);
    for (const mark of marks) {
      expectBare(mark, "imm-bb-scrubber-mark");
      expect(mark.style.left).toMatch(/%$/);
      const hint = (await hintOf(mark)).find((shown) => shown.startsWith(`${text(mark)} (`));
      expect(hint).toMatch(/^.+ \([\d.]+ms\)$/);
    }

    // A marker seeks the paused timeline to its time, and the frame steps move it 16 ms each way.
    const cta = control(root, "button.imm-bb-scrubber-mark", "CTA");
    const ctaMs = Number(
      /\((\d+)ms\)$/.exec((await hintOf(cta)).find((shown) => shown.startsWith("CTA (")) ?? "")?.[1],
    );
    expect(ctaMs).toBeGreaterThan(16);
    await act(async () => cta.click());
    expect(readout(root)).toBe(clock(ctaMs));
    control(root, "button.imm-bb-scrubber-btn", "Play");
    await act(async () => control(root, "button.imm-bb-scrubber-btn", "Step forward 1 frame").click());
    expect(readout(root)).toBe(clock(ctaMs + 16));
    await act(async () => control(root, "button.imm-bb-scrubber-btn", "Step back 1 frame").click());
    expect(readout(root)).toBe(clock(ctaMs));

    await act(async () => control(root, "button.imm-bb-scrubber-btn", "Hide scrubber").click());
    expect(root.querySelector(".imm-bb-scrubber")).toBeNull();
    expect(root.querySelector("button.imm-bb-scrubber-pill")).not.toBeNull();
    await done();
  });

  test("splash scrubber: Replay hides the real window and starts the timeline over", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 0, stage: "splash" }));
    const cta = control(root, "button.imm-bb-scrubber-mark", "CTA");
    await act(async () => cta.click());
    const ctaMs = Number.parseInt(readout(root), 10);
    expect(ctaMs).toBeGreaterThan(1000);
    sent.length = 0;
    await act(async () => control(root, "button.imm-bb-scrubber-btn", "Replay").click());
    expect(sent).toContainEqual({ action: "splashRevealWindow", alpha: 0, durationMs: 0 });
    // It restarts from 0 ms (a 32 ms timer, then the timeline's effect) and plays again, so the readout falls
    // back below the CTA marker. Each turn is its own act, so React commits what the timer set.
    // timeout: a test's wait for the replay; past it the test's own assertion fails.
    const deadline = Date.now() + 3000;
    while (Number.parseInt(readout(root), 10) >= ctaMs && Date.now() < deadline)
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 0));
      });
    expect(Number.parseInt(readout(root), 10)).toBeLessThan(ctaMs);
    await done();
  });
});
