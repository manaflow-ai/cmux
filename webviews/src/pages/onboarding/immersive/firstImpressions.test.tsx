// A new person's first look at the walk: no Dev button, dots only back to stages already seen, the last
// card waits for its Continue, every row button names its row, no helper lines, one wording per action.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { ImmersiveOnboardingRoot, takesArrowKeys, type ImmersivePayload } from "./ImmersiveOnboarding";

const restore = installDom();
const mounted: Array<{ root: Root; el: HTMLElement }> = [];
afterEach(async () => {
  while (mounted.length > 0) {
    const item = mounted.pop()!;
    await act(async () => item.root.unmount());
    item.el.remove();
  }
  document.documentElement.classList.remove("cmux-immersive");
});
afterAll(restore);

function makePayload(overrides: Partial<ImmersivePayload>): ImmersivePayload {
  return {
    immersive: true,
    surface: "overlay",
    stage: "Agents",
    stageIndex: 2,
    isExpandingFromSplash: false,
    beat: 1,
    tourCounter: "1 / 4",
    tourTitle: "",
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: false,
    showDevBar: false,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 1000, height: 600 },
    memberName: "EXPLORER",
    detectedAgentCount: 0,
    agentsLoaded: true,
    agents: [],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    workStyle: "gui",
    density: "default",
    densities: [],
    backgrounds: [],
    cues: [],
    featureFlags: { pricingWall: false, mobileQR: false, cloud: false },
    ...overrides,
  };
}

async function mount(payload: ImmersivePayload) {
  const calls: { op: string; params: Record<string, unknown> }[] = [];
  const client = {
    call: async (op: string, params: unknown) => {
      calls.push({ op, params: params as Record<string, unknown> });
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  await act(async () => reactRoot.render(<ImmersiveOnboardingRoot client={client} initial={payload} />));
  const actions = () => calls.map((c) => c.params.action);
  return { root: el, calls, actions };
}

const buttonNamed = (root: HTMLElement, text: string) =>
  Array.from(root.querySelectorAll("button")).find((b) => b.textContent?.trim() === text);

test("the Dev button shows only where dev tools are allowed (a debug build or the dev flag)", async () => {
  const user = await mount(makePayload({}));
  expect(buttonNamed(user.root, "Dev")).toBeUndefined();
  const dev = await mount(makePayload({ devToolsAllowed: true }));
  expect(buttonNamed(dev.root, "Dev")).toBeDefined();
});

test("step dots go back to stages already seen, never ahead to one not yet shown", async () => {
  const { root, actions } = await mount(makePayload({ stageIndex: 3, seenStageIndices: [0, 1, 2, 3] }));
  const dots = Array.from(root.querySelectorAll<HTMLButtonElement>(".imm-dot-btn"));
  // Splash, Tour, Agents, Permissions, Import, Make cmux yours, Card.
  expect(dots.map((d) => d.disabled)).toEqual([false, false, false, false, true, true, true]);
  expect(dots[5]!.getAttribute("aria-label")).toBe("Step 6: Make cmux yours");
  await act(async () => dots[6]!.click());
  expect(actions()).not.toContain("goTo");
  await act(async () => dots[2]!.click());
  expect(actions()).toContain("goTo");
});

test("the last card waits for its Continue: no walk ends on a timer", async () => {
  const win = window as unknown as { matchMedia?: (q: string) => { matches: boolean } };
  const saved = win.matchMedia;
  let reduced = false;
  win.matchMedia = () => ({ matches: reduced, addEventListener() {}, removeEventListener() {} }) as never;
  try {
    const { root, actions } = await mount(
      makePayload({ stage: "Card", stageIndex: 6, seenStageIndices: [0, 1, 2, 6] }),
    );
    // The old card ended the walk by itself about 1.9 s in.
    await act(async () => new Promise((resolve) => setTimeout(resolve, 2300)));
    expect(actions()).not.toContain("finish");
    expect(root.querySelector(".imm-finale-sub")).toBeNull();
    const cta = root.querySelector<HTMLButtonElement>(".imm-finale-cta");
    expect(cta?.textContent).toContain("Continue");
    expect(cta?.disabled).toBe(false);
    reduced = true; // the click's outro is skipped: finish at once
    await act(async () => cta!.click());
    expect(actions()).toContain("finish");
  } finally {
    win.matchMedia = saved;
  }
});

test("Agents: no Cloud line while Cloud is off, row buttons name their agent, the switch its row", async () => {
  const empty = await mount(makePayload({}));
  expect(empty.root.textContent).not.toContain("Cloud");
  const cloudOn = await mount(makePayload({ featureFlags: { pricingWall: false, mobileQR: false, cloud: true } }));
  expect(cloudOn.root.textContent).toContain("Cloud agents");

  const rows = await mount(
    makePayload({
      agents: [
        { id: "claude", name: "Claude", installed: true, signedIn: false },
        { id: "codex", name: "Codex", installed: false, signedIn: false },
      ],
    }),
  );
  const labels = Array.from(rows.root.querySelectorAll(".imm-subtle-capsule")).map((b) => b.getAttribute("aria-label"));
  expect(labels).toEqual(["Sign In to Claude Code", "Install Codex"]);
  const toggle = rows.root.querySelector('[role="switch"]')!;
  const labelId = toggle.getAttribute("aria-labelledby")!;
  expect(rows.root.querySelector(`[id="${labelId}"]`)?.textContent?.trim()).toBe("Launch at Login");
  expect(rows.root.textContent).not.toContain("Keep your workspaces ready");
  expect(buttonNamed(rows.root, "Next↵")).toBeUndefined();
  expect(buttonNamed(rows.root, "Continue↵")).toBeDefined();
});

test("Permissions: each Allow names its row and the card has no helper line", async () => {
  const { root } = await mount(makePayload({ stage: "Permissions", stageIndex: 3 }));
  const allows = Array.from(root.querySelectorAll(".imm-perm-allow")).map((b) => b.getAttribute("aria-label"));
  expect(allows).toEqual(["Allow Accessibility", "Allow Screenshots"]);
  expect(root.querySelector(".imm-card-sub")).toBeNull();
});

test("iPhone has one way on, Continue, and no helper line", async () => {
  const { root } = await mount(
    makePayload({ stage: "iPhone", stageIndex: 7, featureFlags: { pricingWall: false, mobileQR: true, cloud: false } }),
  );
  expect(buttonNamed(root, "Not Now")).toBeUndefined();
  expect(buttonNamed(root, "Continue↵")).toBeDefined();
  expect(root.querySelector(".imm-card-sub")).toBeNull();
});

test("the host learns when a focused field answers ←/→ itself (the text-size slider)", async () => {
  const { root, calls } = await mount(makePayload({}));
  const range = document.createElement("input");
  range.type = "range";
  const button = document.createElement("button");
  root.append(range, button);
  expect(takesArrowKeys(range)).toBe(true);
  expect(takesArrowKeys(button)).toBe(false);
  await act(async () => range.focus());
  await act(async () => button.focus());
  const focus = calls.filter((c) => c.params.action === "fieldFocus").map((c) => c.params.active);
  expect(focus).toEqual([true, false]);
});
