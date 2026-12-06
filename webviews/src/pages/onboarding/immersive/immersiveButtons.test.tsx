// The immersive onboarding's buttons are ui/Button's `bare` button (check:surface-bypass raw-button),
// and each still draws and acts as the raw <button> it replaced: a native button of type "button" with
// the immersive sheet's own class and none of ui/Button's classes or data attributes (so immersive.css
// draws it as before), the same text or aria-label, the same action sent to the host on click, the same
// disabled state, and Enter and Space left to the browser (no keydown default prevented), so the
// keyboard activates it as before.
import { afterAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../../settings/testDom";

const restore = installDom();
afterAll(restore);
const { ImmersiveOnboardingRoot } = await import("./ImmersiveOnboarding");
const { DENSITY_BODY_POINTS, textSizeChoices } = await import("../../../ui/textSize");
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
    showDevBar: false,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 1200, height: 800 },
    memberName: "Ada",
    detectedAgentCount: 2,
    agentsLoaded: true,
    agents: [
      { id: "claude", name: "Claude", installed: true, signedIn: false },
      { id: "codex", name: "Codex", installed: false, signedIn: false },
    ],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    workStyle: "gui",
    density: "cozy",
    densities: [
      { id: "compact", name: "Compact" },
      { id: "cozy", name: "Default" },
      { id: "comfortable", name: "Comfortable" },
    ],
    textSize: null,
    background: null,
    backgrounds: [{ id: null, name: "None", preview: null }],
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
  await act(async () => page.render(<ImmersiveOnboardingRoot client={client} initial={state} />));
  const done = async () => {
    await act(async () => page.unmount());
    root.remove();
  };
  return { root, sent, done };
}

/** The one button whose class list is exactly `className` and whose text or aria-label is `label`. */
function button(root: HTMLElement, className: string, label: string): HTMLButtonElement {
  const found = [...root.querySelectorAll("button")].filter(
    (el) =>
      el.className === className &&
      (el.getAttribute("aria-label") === label || el.textContent?.replace(/\s+/g, " ").trim() === label),
  );
  expect(found.map((el) => el.className)).toEqual([className]);
  return found[0]!;
}

/** Draws as the raw button did: native, type button, the caller's class only, no ui/Button look. */
function expectRawLook(el: HTMLButtonElement) {
  expect(el.tagName).toBe("BUTTON");
  expect(el.type).toBe("button");
  expect(el.classList.contains("ui-button")).toBe(false);
  expect(el.classList.contains("ui-btn")).toBe(false);
  for (const name of ["data-variant", "data-size", "data-icon", "data-danger"])
    expect(el.hasAttribute(name)).toBe(false);
}

/** Enter and Space reach the browser's own activation of a native button: nothing prevents them. */
function expectKeyboardActivation(el: HTMLButtonElement) {
  for (const key of ["Enter", " "]) {
    const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    el.dispatchEvent(event);
    expect(event.defaultPrevented).toBe(false);
  }
  expect(el.tabIndex).toBeGreaterThanOrEqual(0);
}

async function click(el: HTMLElement) {
  await act(async () => el.click());
}

/** Clicks `el` and expects exactly `action` (with `extra`) sent to the host. */
async function expectSends(
  sent: Array<Record<string, unknown>>,
  el: HTMLButtonElement,
  action: string,
  extra: Record<string, unknown> = {},
) {
  sent.length = 0;
  await click(el);
  expect(sent).toEqual([{ action, ...extra }]);
}

describe("immersive onboarding buttons keep their look and behavior", () => {
  test("no button takes ui/Button's look", async () => {
    for (const state of [
      payload(),
      payload({ showDevBar: true, stageIndex: 3 }),
      payload({ stageIndex: 4, stage: "import" }),
      payload({ stageIndex: 5, stage: "yours" }),
      payload({ surface: "tourBottom", stageIndex: 1, beat: 2 }),
    ]) {
      const { root, done } = await mount(state);
      expect(root.querySelectorAll("button").length).toBeGreaterThan(0);
      for (const el of root.querySelectorAll("button")) expectRawLook(el);
      await done();
    }
  });

  test("top chrome: Back, mute, Skip and Dev", async () => {
    const { root, sent, done } = await mount(payload());
    const back = button(root, "imm-skip-btn imm-back-btn", "Back");
    expectKeyboardActivation(back);
    await expectSends(sent, back, "goBack");
    const mute = button(root, "imm-icon-btn", "Mute sound");
    expect(mute.getAttribute("data-muted")).toBe("false");
    await expectSends(sent, mute, "toggleMute");
    await expectSends(sent, button(root, "imm-skip-btn", "Skip"), "finish", { completed: false });
    await expectSends(sent, button(root, "imm-skip-btn", "Dev"), "toggleDevBar");
    await done();
  });

  test("dev bar chips and actions", async () => {
    const { root, sent, done } = await mount(payload({ showDevBar: true, stageIndex: 3 }));
    const splash = button(root, "imm-dev-chip", "1 Splash");
    expect(splash.getAttribute("data-active")).toBe("false");
    await expectSends(sent, splash, "goTo", { stageIndex: 0 });
    await expectSends(sent, button(root, "imm-dev-chip", "2c"), "setBeat", { beat: 3 });
    const perms = button(root, "imm-dev-chip", "4 Perms");
    expect(perms.getAttribute("data-active")).toBe("true");
    await expectSends(sent, perms, "goTo", { stageIndex: 3 });
    await expectSends(sent, button(root, "imm-dev-chip", "7 Card"), "goTo", { stageIndex: 6 });
    await expectSends(sent, button(root, "imm-dev-action", "Sim Grant"), "simGrant");
    await done();
  });

  test("step dots", async () => {
    const { root, sent, done } = await mount(payload());
    const dots = [...root.querySelectorAll<HTMLButtonElement>("button.imm-dot-btn")];
    expect(dots.map((dot) => dot.getAttribute("aria-label"))).toEqual([
      "Step 1: Splash",
      "Step 2: Live Tour",
      "Step 3: Agents",
      "Step 4: Permissions",
      "Step 5: Import",
      "Step 6: Make Yours",
      "Step 7: Card",
    ]);
    expect(dots.map((dot) => dot.getAttribute("aria-current"))).toEqual([null, null, "step", null, null, null, null]);
    expectKeyboardActivation(dots[4]!);
    await expectSends(sent, dots[4]!, "goTo", { stageIndex: 4 });
    await done();
  });

  test("tour: shortcut pills, Continue and Skip step", async () => {
    const { root, sent, done } = await mount(
      payload({
        surface: "tourBottom",
        stageIndex: 1,
        beat: 2,
        isCurrentBeatGated: true,
        nextRequiredShortcutID: "openBrowser",
        completedShortcuts: ["splitRight"],
      }),
    );
    const doneShortcut = button(root, "imm-keycap-pill", "✓⌘ DSplit Right");
    expect(doneShortcut.disabled).toBe(true);
    sent.length = 0;
    await click(doneShortcut);
    expect(sent).toEqual([]);
    const next = button(root, "imm-keycap-pill", "2⇧ ⌘ LOpen Browser");
    expect(next.disabled).toBe(false);
    expect(next.getAttribute("data-next")).toBe("true");
    expectKeyboardActivation(next);
    await expectSends(sent, next, "triggerShortcut", { id: "openBrowser" });
    const advance = button(root, "imm-continue-pill", "Continue");
    expect(advance.getAttribute("data-gated")).toBe("true");
    await expectSends(sent, advance, "advance");
    await expectSends(sent, button(root, "imm-quiet-skip", "Skip step"), "advance", { force: true });
    await done();
  });

  test("agents: Install, Sign In, Launch at Login and Next", async () => {
    const { root, sent, done } = await mount(payload());
    await expectSends(sent, button(root, "imm-subtle-capsule", "Sign In"), "agentSignIn", { id: "claude" });
    await expectSends(sent, button(root, "imm-subtle-capsule", "Install"), "agentInstall", { id: "codex" });
    const launch = root.querySelector<HTMLButtonElement>("button.imm-switch")!;
    expectRawLook(launch);
    expect(launch.getAttribute("role")).toBe("switch");
    expect(launch.getAttribute("aria-checked")).toBe("false");
    await expectSends(sent, launch, "toggleLaunchAtLogin");
    const next = button(root, "imm-primary-full", "Next↵");
    sent.length = 0;
    await act(async () => {
      next.dispatchEvent(new window.MouseEvent("mouseover", { bubbles: true, relatedTarget: document.body }));
    });
    expect(sent).toEqual([{ action: "playCue", cue: "hover" }]);
    await expectSends(sent, next, "goTo", { stageIndex: 3 });
    await done();
  });

  test("permissions: Allow, Open Settings and Not Now", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 3, stage: "permissions" }));
    const allows = [...root.querySelectorAll<HTMLButtonElement>("button.imm-perm-allow")];
    expect(allows.map((el) => el.textContent)).toEqual(["Allow", "Allow"]);
    await expectSends(sent, allows[0]!, "allowPermission", { pane: "accessibility" });
    await expectSends(sent, allows[1]!, "allowPermission", { pane: "screenRecording" });
    await expectSends(sent, button(root, "imm-primary-full", "Open Settings"), "allowNextPermission");
    await expectSends(sent, button(root, "imm-quiet-link", "Not Now"), "goTo", { stageIndex: 4 });
    await done();
  });

  test("import: profile check, data kinds, history sync and the footer", async () => {
    const importer: NonNullable<ImmersivePayload["importer"]> = {
      phase: "ready",
      rows: [
        { kind: "profile", id: "chrome:Default", browser: "chrome", browserName: "Chrome", checked: true },
        { kind: "awaiting", browser: "safari", browserName: "Safari" },
      ],
      editable: true,
      targetChoices: [],
      targetFixed: false,
      kindChoices: ["bookmarks", "history"],
      kinds: ["bookmarks"],
      keepsHistoryInSync: false,
      offersPasswordCSV: false,
    };
    const { root, sent, done } = await mount(
      payload({ stageIndex: 4, stage: "import", importer, importerCanStart: true }),
    );
    const check = button(root, "imm-import-check", "Import from Chrome");
    expect(check.getAttribute("role")).toBe("checkbox");
    expect(check.getAttribute("aria-checked")).toBe("true");
    await expectSends(sent, check, "importToggleProfile", { id: "chrome:Default" });
    await expectSends(sent, button(root, "imm-subtle-capsule", "Allow Access…"), "importAskAccess", {
      browser: "safari",
    });
    const history = button(root, "imm-import-kind-pill", "History");
    expect(history.getAttribute("aria-checked")).toBe("false");
    await expectSends(sent, history, "importToggleKind", { kind: "history" });
    // Keep in sync is off until History is picked: disabled, and a click sends nothing.
    const sync = root.querySelector<HTMLButtonElement>(".imm-import-sync-row button.imm-switch")!;
    expectRawLook(sync);
    expect(sync.disabled).toBe(true);
    sent.length = 0;
    await click(sync);
    expect(sent).toEqual([]);
    await expectSends(sent, button(root, "imm-primary-full", "Import Selected↵"), "importStart");
    await expectSends(sent, button(root, "imm-quiet-link", "Import from Files…"), "importFromFiles");
    await expectSends(sent, button(root, "imm-quiet-link", "Skip for now"), "goTo", { stageIndex: 5 });
    await done();
  });

  test("make it yours: workflow, density, text size and Continue", async () => {
    const sizes = textSizeChoices(DENSITY_BODY_POINTS.cozy!);
    const smallest = sizes[0]!.points!;
    const { root, sent, done } = await mount(payload({ stageIndex: 5, stage: "yours", textSize: smallest }));
    const terminal = [...root.querySelectorAll<HTMLButtonElement>("button.imm-wf-card")][1]!;
    expectRawLook(terminal);
    expect(terminal.getAttribute("data-active")).toBe("false");
    await expectSends(sent, terminal, "setWorkStyle", { value: "terminal" });
    const compact = button(root, "imm-seg-btn", "Compact");
    expect(compact.getAttribute("role")).toBe("radio");
    expect(compact.getAttribute("aria-checked")).toBe("false");
    await expectSends(sent, compact, "setDensity", { value: "compact" });
    const smaller = button(root, "imm-textsize-a imm-textsize-a--sm", "Smaller text size");
    expect(smaller.disabled).toBe(true);
    const larger = button(root, "imm-textsize-a imm-textsize-a--lg", "Larger text size");
    expect(larger.disabled).toBe(false);
    await expectSends(sent, larger, "setTextSize", { points: sizes[1]!.points });
    await expectSends(sent, button(root, "imm-primary-full", "Continue↵"), "goTo", { stageIndex: 6 });
    await expectSends(sent, button(root, "imm-quiet-link", "Reset to Defaults"), "resetMakeItYours");
    // The bottom Continue is out of the tab order while the panel shows.
    const bottom = button(root, "imm-primary-pill imm-tour-next imm-yours-bottom-next", "Continue↵");
    expect(bottom.tabIndex).toBe(-1);
    expect(bottom.getAttribute("aria-hidden")).toBe("true");
    await done();
  });

  test("splash: Get Started, playback speeds and the Scrub pill", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 0, stage: "splash", showDevBar: true }));
    const start = button(root, "imm-bb-hero-cta", "Get Started↵");
    expectRawLook(start);
    expect(start.disabled).toBe(false);
    expectKeyboardActivation(start);
    await expectSends(sent, start, "beginTourFromSplash");
    const speeds = [...root.querySelectorAll<HTMLButtonElement>("button.imm-bb-scrubber-spd")];
    expect(speeds.length).toBeGreaterThan(1);
    for (const el of speeds) expectRawLook(el);
    await click(speeds[1]!);
    expect(speeds[1]!.getAttribute("data-active")).toBe("true");
    // Closing the scrubber leaves its pill, which opens it again.
    await click(root.querySelector<HTMLButtonElement>(".imm-bb-scrubber-row > button:last-of-type")!);
    const pill = button(root, "imm-bb-scrubber-pill", "Scrub");
    await click(pill);
    expect(root.querySelector(".imm-bb-scrubber")).not.toBeNull();
    await done();
  });

  test("splash: Get Started is disabled while the stage expands", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 0, stage: "splash", isExpandingFromSplash: true }));
    const start = button(root, "imm-bb-hero-cta", "Get Started↵");
    expect(start.disabled).toBe(true);
    sent.length = 0;
    await click(start);
    expect(sent.filter((params) => params.action === "beginTourFromSplash")).toEqual([]);
    await done();
  });
});
