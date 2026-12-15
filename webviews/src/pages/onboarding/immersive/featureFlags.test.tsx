import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import table from "../generated/strings.json";
import { ImmersiveOnboardingRoot, type ImmersivePayload } from "./ImmersiveOnboarding";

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
    stage: "Permissions",
    stageIndex: 3,
    isExpandingFromSplash: false,
    beat: 1,
    tourCounter: "1 / 4",
    tourTitle: "",
    tourSubtitle: "",
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: false,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 1000, height: 600 },
    memberName: "EXPLORER",
    detectedAgentCount: 1,
    agentsLoaded: true,
    agents: [],
    launchAtLogin: false,
    accessibilityGranted: true,
    screenRecordingGranted: true,
    allPermissionsGranted: true,
    workStyle: "gui",
    density: "default",
    densities: [],
    backgrounds: [],
    cues: [],
    ...overrides,
  };
}

async function mount(payload: ImmersivePayload) {
  const calls: { op: string; params: unknown }[] = [];
  let push: ((next: ImmersivePayload) => void) | null = null;
  const client: PageClient = {
    call: async <R,>(op: string, params: unknown): Promise<R> => {
      calls.push({ op, params });
      return {} as R;
    },
    subscribe: async <E,>(_stream: string, cb: (val: E, seq: number) => void) => {
      push = (next) => cb(next as unknown as E, 0);
      return () => {
        push = null;
      };
    },
    handle: () => () => {},
  };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  await act(async () =>
    reactRoot.render(
      <ImmersiveOnboardingRoot client={client} initial={payload} strings={createStrings(table, ["en"])} />,
    ),
  );
  return { root: el, calls, push: (next: ImmersivePayload) => act(async () => push?.(next)) };
}

test("StepDots keeps Cloud and billing out of onboarding even when legacy flags are present", async () => {
  const offPayload = makePayload({
    featureFlags: { pricingWall: false, mobileQR: false },
  });
  const { root, push } = await mount(offPayload);
  expect(root.querySelectorAll(".imm-dot-btn")).toHaveLength(5);

  await push(
    makePayload({
      featureFlags: { pricingWall: true, mobileQR: true },
    }),
  );
  const labels = Array.from(root.querySelectorAll(".imm-dot-btn")).map((b) => b.getAttribute("aria-label"));
  expect(labels).toHaveLength(6);
  expect(labels[2]).toBe("Step 3: iPhone");
  expect(labels.some((l) => l?.includes("Plans"))).toBe(false);
  expect(labels.some((l) => l?.includes("Cloud"))).toBe(false);

  await push(offPayload);
  expect(root.querySelectorAll(".imm-dot-btn")).toHaveLength(5);
});

test("StepDots filters legacy Plans entries from configured stages", async () => {
  const { root } = await mount(
    makePayload({
      activeStages: [
        { stageIndex: 0, label: "Splash" },
        { stageIndex: 1, label: "Live Tour" },
        { stageIndex: 2, label: "Agents" },
        { stageIndex: 3, label: "Permissions" },
        { stageIndex: 4, label: "Import" },
        { stageIndex: 5, label: "Make Yours" },
        { stageIndex: 6, label: "Card" },
        { stageIndex: 8, label: "Plans" },
      ],
    }),
  );

  const labels = Array.from(root.querySelectorAll(".imm-dot-btn")).map((b) => b.getAttribute("aria-label"));
  expect(labels).toHaveLength(5);
  expect(labels.some((label) => label?.includes("Plans"))).toBe(false);
});

test("renders MobileQR with default and custom TestFlight URLs", async () => {
  const defaultQr = await mount(
    makePayload({
      stage: "iPhone",
      stageIndex: 7,
      featureFlags: { pricingWall: false, mobileQR: true },
      mobileQRDataURI: "data:image/png;base64,iVBORw0KGgo=",
    }),
  );
  expect(defaultQr.root.querySelector(".imm-row-detail")?.textContent).toBe("testflight.apple.com/join/FFa4a52f");

  const qr = await mount(
    makePayload({
      stage: "iPhone",
      stageIndex: 7,
      featureFlags: {
        pricingWall: false,
        mobileQR: true,
        mobileQRURL: "https://testflight.apple.com/join/Custom99",
      },
      mobileQRDataURI: "data:image/png;base64,iVBORw0KGgo=",
      mobileQRURL: "https://testflight.apple.com/join/Custom99",
    }),
  );
  expect(qr.root.querySelector(".imm-card-title")?.textContent).toBe("cmux on iPhone");
  expect(qr.root.querySelector(".imm-row-detail")?.textContent).toBe("testflight.apple.com/join/Custom99");
  expect(qr.root.querySelector<HTMLImageElement>(".imm-qr-img")?.src).toContain("data:image/png;base64");
  await act(async () => qr.root.querySelector<HTMLButtonElement>(".imm-primary-full")?.click());
  expect(qr.calls.some((c) => (c.params as { action?: string })?.action === "nextStage")).toBe(true);

  const onboarding = await mount(
    makePayload({
      stage: "Make Yours",
      stageIndex: 5,
      featureFlags: { pricingWall: true, mobileQR: false },
    }),
  );
  expect(onboarding.root.textContent).not.toContain("Choose Your Plan");
  expect(onboarding.root.querySelector('[data-action="subscribe"]')).toBeNull();
});

test("does not offer GitHub Copilot in the Agents stage", async () => {
  const agents = await mount(
    makePayload({
      stage: "Agents",
      stageIndex: 2,
      agentsLoaded: true,
      agents: [
        { id: "github-copilot", name: "GitHub Copilot", installed: true, signedIn: true },
        { id: "claude", name: "Claude", installed: true, signedIn: true },
      ],
    }),
  );
  expect(agents.root.textContent).toContain("Claude Code");
  expect(agents.root.textContent).not.toContain("GitHub Copilot");
});
