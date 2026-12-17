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
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";

const restore = installDom();
afterAll(restore);
const { ImmersiveOnboardingRoot } = await import("./ImmersiveOnboarding");
const { DENSITY_BODY_POINTS, textSizeChoices } = await import("../../../ui/textSize");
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
  await act(async () =>
    page.render(<ImmersiveOnboardingRoot client={client} initial={state} strings={createStrings(table, ["en"])} />),
  );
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
  test("immersive chrome retains its bare buttons", async () => {
    for (const state of [
      payload(),
      payload({ stageIndex: 3 }),
      payload({ stageIndex: 4, stage: "import" }),
      payload({ stageIndex: 5, stage: "yours" }),
      payload({ surface: "tourBottom", stageIndex: 1, beat: 2 }),
    ]) {
      const { root, done } = await mount(state);
      expect(root.querySelectorAll("button").length).toBeGreaterThan(0);
      for (const el of root.querySelectorAll("button")) {
        if (!el.closest(".imm-agents")) expectRawLook(el);
      }
      await done();
    }
  });

  test("top chrome: Back, mute, Skip and no Dev controls", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 4 }));
    const back = button(root, "imm-skip-btn imm-back-btn", "Back");
    expectKeyboardActivation(back);
    await expectSends(sent, back, "goBack");
    const mute = button(root, "imm-icon-btn", "Mute sound");
    expect(mute.getAttribute("data-muted")).toBe("false");
    await expectSends(sent, mute, "toggleMute");
    await expectSends(sent, button(root, "imm-skip-btn", "Skip"), "finish", { completed: false });
    expect(root.querySelector(".imm-dev-bar")).toBeNull();
    expect([...root.querySelectorAll("button")].some((el) => el.textContent?.trim() === "Dev")).toBe(false);
    await done();

    // Live Tour and Permissions (first post-tour stage) have no Back button. Import can go back to Permissions.
    const tour = await mount(payload({ surface: "tourTop", stageIndex: 1, beat: 2 }));
    expect(tour.root.querySelector(".imm-back-btn")).toBeNull();
    expect(tour.root.querySelector(".imm-dev-bar")).toBeNull();
    await tour.done();
    const perms = await mount(payload({ stageIndex: 3 }));
    expect(perms.root.querySelector(".imm-back-btn")).toBeNull();
    await perms.done();
    const imp = await mount(payload({ stageIndex: 4 }));
    expect(imp.root.querySelector(".imm-back-btn") !== null).toBe(true);
    await imp.done();
  });

  test("top chrome: Skip step on every part after the welcome, none on the welcome or the last card", async () => {
    // 1 Live Tour (its top HUD), 2 Agents, 3 Permissions, 4 Import, 5 Make Yours (the iPhone and Plans stages share it).
    for (const [stageIndex, surface] of [
      [1, "tourTop"],
      [2, "overlay"],
      [3, "overlay"],
      [4, "overlay"],
      [5, "overlay"],
    ] as const) {
      const { root, sent, done } = await mount(payload({ stageIndex, surface, beat: 2 }));
      const skipStep = button(root, "imm-skip-btn", "Skip step");
      expectRawLook(skipStep);
      expectKeyboardActivation(skipStep);
      await expectSends(sent, skipStep, "skipStep");
      await expectSends(sent, button(root, "imm-skip-btn", "Skip"), "finish", { completed: false });
      await done();
    }
    const welcome = await mount(payload({ stageIndex: 0, stage: "splash" }));
    expect([...welcome.root.querySelectorAll("button")].some((el) => el.textContent?.trim() === "Skip step")).toBe(false);
    await welcome.done();
  });

  test("step dots", async () => {
    // Hidden on Splash and Live Tour; shown starting from Permissions / Computer Use
    const splash = await mount(payload({ stageIndex: 0 }));
    expect(splash.root.querySelectorAll("button.imm-dot-btn").length).toBe(0);
    await splash.done();

    const tour = await mount(payload({ surface: "tourBottom", stageIndex: 1, beat: 2 }));
    expect(tour.root.querySelectorAll("button.imm-dot-btn").length).toBe(0);
    await tour.done();

    const { root, sent, done } = await mount(payload({ stageIndex: 3 }));
    const dots = [...root.querySelectorAll<HTMLButtonElement>("button.imm-dot-btn")];
    expect(dots.map((dot) => dot.getAttribute("aria-label"))).toEqual([
      "Step 1: Permissions",
      "Step 2: Import",
      "Step 3: Make Yours",
      "Step 4: Card",
    ]);
    expect(dots.map((dot) => dot.getAttribute("aria-current"))).toEqual(["step", null, null, null]);
    expectKeyboardActivation(dots[1]!);
    await expectSends(sent, dots[1]!, "goTo", { stageIndex: 4 });
    await done();
  });

  test("tour: shortcut pills and Continue with no Skip step button", async () => {
    const { root, sent, done } = await mount(
      payload({
        surface: "tourBottom",
        stageIndex: 1,
        beat: 2,
        isCurrentBeatGated: true,
        nextRequiredShortcutID: "focusLocation",
        completedShortcuts: ["splitRight"],
      }),
    );
    const doneShortcut = button(root, "imm-keycap-pill", "✓⌘ DSplit Right");
    expect(doneShortcut.disabled).toBe(true);
    sent.length = 0;
    await click(doneShortcut);
    expect(sent).toEqual([]);
    const next = button(root, "imm-keycap-pill", "2⌘ LFocus Search");
    expect(next.disabled).toBe(false);
    expect(next.getAttribute("data-next")).toBe("true");
    expectKeyboardActivation(next);
    await expectSends(sent, next, "triggerShortcut", { id: "focusLocation" });
    const advance = button(root, "imm-continue-pill", "Continue");
    expect(advance.getAttribute("data-gated")).toBe("true");
    await expectSends(sent, advance, "advance");
    expect(root.querySelector(".imm-quiet-skip")).toBeNull();
    expect([...root.querySelectorAll("button")].some((el) => el.textContent?.includes("Skip step"))).toBe(false);
    await done();

    // Beat 4 hides Next until the "1 new message" spotlight completes, then reveals Next.
    const beat4Pending = await mount(
      payload({
        surface: "tourBottom",
        stageIndex: 1,
        beat: 4,
        isCurrentBeatGated: true,
        tourInteractiveComplete: false,
      }),
    );
    expect(beat4Pending.root.querySelector(".imm-tour-controls")).toBeNull();
    await beat4Pending.done();

    const beat4Ready = await mount(
      payload({
        surface: "tourBottom",
        stageIndex: 1,
        beat: 4,
        isCurrentBeatGated: false,
        tourInteractiveComplete: true,
      }),
    );
    await expectSends(beat4Ready.sent, button(beat4Ready.root, "imm-primary-pill imm-tour-next", "Next↵"), "advance");
    await beat4Ready.done();
  });

  test("agents: Launch at Login and Next", async () => {
    const { root, sent, done } = await mount(payload());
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
    await expectSends(sent, next, "nextStage");
    await done();
  });

  test("permissions: Allow, Open Settings and Not Now", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 3, stage: "permissions" }));
    const allows = [...root.querySelectorAll<HTMLButtonElement>("button.imm-perm-allow")];
    expect(allows.map((el) => el.textContent)).toEqual(["Allow", "Allow"]);
    await expectSends(sent, allows[0]!, "allowPermission", { pane: "accessibility" });
    await expectSends(sent, allows[1]!, "allowPermission", { pane: "screenRecording" });
    await expectSends(sent, button(root, "imm-primary-full", "Open Settings"), "allowNextPermission");
    await expectSends(sent, button(root, "imm-quiet-link", "Not Now"), "nextStage");
    await done();
  });

  // The browser rows, data kinds and history sync are onboarding/BrowserImportView.tsx's (shared with
  // the classic onboarding); this sheet draws the footer under them.
  test("import: Import Selected, Import from Files… and Skip for now", async () => {
    const importer: NonNullable<ImmersivePayload["importer"]> = {
      phase: "ready",
      rows: [{ kind: "profile", id: "chrome:Default", browser: "chrome", browserName: "Chrome", checked: true }],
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
    const start = button(root, "imm-primary-full", "Import Selected↵");
    expectRawLook(start);
    expectKeyboardActivation(start);
    await expectSends(sent, start, "importStart");
    await expectSends(sent, button(root, "imm-quiet-link", "Import from Files…"), "importFromFiles");
    await expectSends(sent, button(root, "imm-quiet-link", "Skip for now"), "nextStage");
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
    await expectSends(sent, button(root, "imm-primary-full", "Continue↵"), "nextStage");
    await expectSends(sent, button(root, "imm-quiet-link", "Reset to Defaults"), "resetMakeItYours");
    // The bottom Continue is out of the tab order while the panel shows.
    const bottom = button(root, "imm-primary-pill imm-tour-next imm-yours-bottom-next", "Continue↵");
    expect(bottom.tabIndex).toBe(-1);
    expect(bottom.getAttribute("aria-hidden")).toBe("true");
    await done();
  });

  test("splash: Get Started renders without any scrubber or Dev controls", async () => {
    const { root, sent, done } = await mount(payload({ stageIndex: 0, stage: "splash" }));
    const start = button(root, "imm-bb-hero-cta", "Get Started↵");
    expectRawLook(start);
    expect(start.disabled).toBe(false);
    expectKeyboardActivation(start);
    await expectSends(sent, start, "beginTourFromSplash");
    expect(root.querySelector(".imm-bb-scrubber")).toBeNull();
    expect(root.querySelector(".imm-bb-scrubber-pill")).toBeNull();
    expect(root.querySelector(".imm-dev-bar")).toBeNull();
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

  test("splash: Skip to Terminal always, Import from cmux Classic only with classic data", async () => {
    const without = await mount(payload({ stageIndex: 0, stage: "splash" }));
    const terminal = button(without.root, "imm-bb-alt-btn", "Skip to Terminal");
    expectRawLook(terminal);
    expectKeyboardActivation(terminal);
    await expectSends(without.sent, terminal, "leave", { intent: "terminal" });
    expect(without.root.querySelector('[data-testid="imm-splash-import-classic"]')).toBeNull();
    await without.done();

    for (const phase of ["checking", "unavailable", "alreadyImported"]) {
      const other = await mount(payload({ stageIndex: 0, stage: "splash", classicImport: classic(phase) }));
      expect(other.root.querySelector('[data-testid="imm-splash-import-classic"]')).toBeNull();
      await other.done();
    }

    const withData = await mount(payload({ stageIndex: 0, stage: "splash", classicImport: classic("available") }));
    const importClassic = button(withData.root, "imm-bb-alt-btn", "Import from cmux Classic");
    expectRawLook(importClassic);
    expectKeyboardActivation(importClassic);
    await expectSends(withData.sent, importClassic, "leave", { intent: "importClassic" });
    await withData.done();
  });

  test("splash: the ways out are disabled while the stage expands", async () => {
    const { root, sent, done } = await mount(
      payload({ stageIndex: 0, stage: "splash", isExpandingFromSplash: true, classicImport: classic("available") }),
    );
    for (const label of ["Skip to Terminal", "Import from cmux Classic"]) {
      const el = button(root, "imm-bb-alt-btn", label);
      expect(el.disabled).toBe(true);
      await click(el);
    }
    expect(sent.filter((params) => params.action === "leave")).toEqual([]);
    await done();
  });
});

function classic(phase: string): NonNullable<ImmersivePayload["classicImport"]> {
  return { phase, progress: 0, workspaces: 0, settingsOnly: false, message: null };
}
