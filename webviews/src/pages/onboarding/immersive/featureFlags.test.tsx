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

test("StepDots dynamically toggles gated onboarding stages on and off via featureFlags", async () => {
  const offPayload = makePayload({
    featureFlags: { pricingWall: false, mobileQR: false },
  });
  const { root, push } = await mount(offPayload);
  expect(root.querySelectorAll(".imm-dot-btn").length).toBe(4);

  await push(
    makePayload({
      featureFlags: { pricingWall: true, mobileQR: true },
    }),
  );
  const labels = Array.from(root.querySelectorAll(".imm-dot-btn")).map((b) => b.getAttribute("aria-label"));
  expect(labels.length).toBe(6);
  expect(labels[1]).toContain("iPhone");
  expect(labels[4]).toContain("Plans");
  expect(labels.some((l) => l?.includes("Agents"))).toBe(false);
  expect(labels.some((l) => l?.includes("Cloud"))).toBe(false);

  await push(offPayload);
  expect(root.querySelectorAll(".imm-dot-btn").length).toBe(4);
});

test("renders MobileQR with cmux.com/ios caption, App Store QR target, and PricingWall actions", async () => {
  const defaultQr = await mount(
    makePayload({
      stage: "iPhone",
      stageIndex: 7,
      featureFlags: { pricingWall: false, mobileQR: true },
      mobileQRDataURI: "data:image/png;base64,iVBORw0KGgo=",
    }),
  );
  expect(defaultQr.root.querySelector(".imm-row-detail")?.textContent).toBe("cmux.com/ios");
  expect(defaultQr.root.querySelector<HTMLImageElement>(".imm-qr-img")?.alt).toBe(
    "QR code for https://apps.apple.com/us/app/cmux/id6783338052",
  );

  const qr = await mount(
    makePayload({
      stage: "iPhone",
      stageIndex: 7,
      featureFlags: {
        pricingWall: false,
        mobileQR: true,
        mobileQRURL: "https://apps.apple.com/us/app/cmux/id9999999999",
      },
      mobileQRDataURI: "data:image/png;base64,iVBORw0KGgo=",
      mobileQRURL: "https://apps.apple.com/us/app/cmux/id9999999999",
    }),
  );
  expect(qr.root.querySelector(".imm-card-title")?.textContent).toBe("Get cmux on your phone");
  expect(qr.root.querySelector(".imm-row-detail")?.textContent).toBe("cmux.com/ios");
  expect(qr.root.querySelector<HTMLImageElement>(".imm-qr-img")?.alt).toBe(
    "QR code for https://apps.apple.com/us/app/cmux/id9999999999",
  );
  expect(qr.root.querySelector<HTMLImageElement>(".imm-qr-img")?.src).toContain("data:image/png;base64");
  expect(qr.root.querySelector<HTMLImageElement>(".imm-mobile-phone-img")).not.toBeNull();
  expect(qr.root.querySelector(".imm-quiet-link")).toBeNull();
  await act(async () => qr.root.querySelector<HTMLButtonElement>(".imm-mobile-copy-btn")?.click());
  expect(qr.root.querySelector(".imm-row-detail")?.textContent).toBe("Copied");
  await act(async () => qr.root.querySelector<HTMLButtonElement>(".imm-primary-full")?.click());
  expect(qr.calls.some((c) => (c.params as { action?: string })?.action === "nextStage")).toBe(true);

  const pricing = await mount(
    makePayload({
      stage: "Plans",
      stageIndex: 8,
      featureFlags: { pricingWall: true, mobileQR: false },
      isSignedInToCmux: false,
    }),
  );
  expect(pricing.root.querySelector(".imm-card-title")?.textContent).toBe("Choose Your Plan");
  const tiers = pricing.root.querySelectorAll<HTMLElement>(".imm-plan-tier");
  expect(Array.from(tiers, (tier) => tier.querySelector(".imm-plan-tier-price")?.textContent)).toEqual([
    "$20/mo",
    "$50/mo",
    "$200/mo",
  ]);
  expect(
    Array.from(tiers, (tier) => Array.from(tier.querySelectorAll(".imm-plan-tier-specs li"), (li) => li.textContent)),
  ).toEqual([
    ["4 vCPU, 16 GB RAM", "64 GB disk per VM", "Up to 8 machines", "30,000 machine minutes", "Included models & sync"],
    [
      "8 vCPU, 32 GB RAM",
      "128 GB disk per VM",
      "Up to 32 machines",
      "75,000 machine minutes",
      "Included models & sync",
    ],
    [
      "32 vCPU, 64 GB RAM",
      "256 GB disk per VM",
      "Up to 64 machines",
      "300,000 machine minutes",
      "Included models & sync",
    ],
  ]);
  expect(tiers[2].querySelector(".imm-plan-tier-tagline")?.textContent).toContain("up to 64 machines");
  expect(pricing.root.querySelector('.imm-plan-tier[data-plan="next_pro"]')?.getAttribute("data-featured")).toBe(
    "true",
  );
  const plusBtn = pricing.root.querySelector<HTMLButtonElement>('[data-action="subscribe"][data-plan="next_plus"]');
  await act(async () => plusBtn?.click());
  expect(
    pricing.calls.some(
      (c) =>
        (c.params as { action?: string; plan?: string })?.action === "openBilling" &&
        (c.params as { plan?: string })?.plan === "next_plus",
    ),
  ).toBe(true);

  const signInBtn = pricing.root.querySelector<HTMLButtonElement>(".imm-plans-signin-link");
  await act(async () => signInBtn?.click());
  expect(pricing.calls.some((c) => (c.params as { action?: string })?.action === "cmuxSignIn")).toBe(true);

  const freeBtn = pricing.root.querySelector<HTMLButtonElement>(".imm-plans-free-btn");
  await act(async () => freeBtn?.click());
  expect(pricing.calls.some((c) => (c.params as { action?: string })?.action === "nextStage")).toBe(true);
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
