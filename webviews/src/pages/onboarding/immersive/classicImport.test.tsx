import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import {
  ImmersiveOnboardingRoot,
  type ImmersiveClassicImportPayload,
  type ImmersivePayload,
} from "./ImmersiveOnboarding";

const strings = createStrings(table, ["en"]);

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

function basePayload(classicImport?: ImmersiveClassicImportPayload | null): ImmersivePayload {
  return {
    immersive: true,
    surface: "overlay",
    stage: "Import",
    stageIndex: 4,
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
    showDevBar: false,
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
    importer: {
      phase: "ready",
      rows: [],
      editable: true,
      targetChoices: [],
      targetFixed: false,
      kindChoices: [],
      kinds: [],
      keepsHistoryInSync: false,
      offersPasswordCSV: false,
    },
    importerCanStart: false,
    classicImport,
    workStyle: "gui",
    density: "default",
    densities: [],
    backgrounds: [],
    cues: [],
  };
}

async function mount(classicImport?: ImmersiveClassicImportPayload | null) {
  const calls: { op: string; params: unknown }[] = [];
  const client = {
    call: async (op: string, params: unknown) => {
      calls.push({ op, params });
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  await act(async () =>
    reactRoot.render(
      <ImmersiveOnboardingRoot client={client} initial={basePayload(classicImport)} strings={strings} />,
    ),
  );
  return { root: el, calls };
}

test("hides cmux Classic card and keeps browser title when classic is unavailable", async () => {
  const { root } = await mount({ phase: "unavailable", progress: 0, workspaces: 0, settingsOnly: false });
  expect(root.querySelector(".imm-classic-card")).toBeNull();
  expect(root.querySelector(".imm-card-title")?.textContent).toBe("Import Browser Data");
});

test("shows cmux Classic import card when available and sends importClassic on click", async () => {
  const { root, calls } = await mount({ phase: "available", progress: 0, workspaces: 0, settingsOnly: false });
  expect(root.querySelector(".imm-card-title")?.textContent).toBe("Import Your Data");
  const card = root.querySelector(".imm-classic-card");
  expect(card).not.toBeNull();
  expect(card!.textContent).toContain("cmux Classic");
  expect(card!.textContent).toContain("Opens saved pages, reconnects SSH hosts, and resumes chats.");
  const btn = card!.querySelector<HTMLButtonElement>("button");
  expect(btn?.textContent?.trim()).toBe("Import");
  await act(async () => btn!.click());
  expect(
    calls.some(
      (c) => c.op === "cmux.onboarding.immersive" && (c.params as { action?: string })?.action === "importClassic",
    ),
  ).toBe(true);
});

test("shows progress and disables Continue while cmux Classic is importing", async () => {
  const { root } = await mount({ phase: "importing", progress: 0.5, workspaces: 0, settingsOnly: false });
  expect(root.querySelector(".imm-classic-card")?.textContent).toContain("50%");
  expect(root.querySelector(".imm-classic-progress")).not.toBeNull();
  const primary = root.querySelector<HTMLButtonElement>(".imm-primary-full");
  expect(primary?.disabled).toBe(true);
  expect(primary?.textContent).toContain("Importing cmux Classic");
});

test("shows imported workspace count when done and retry when classic is running", async () => {
  const { root: doneRoot } = await mount({
    phase: "done",
    progress: 1,
    workspaces: 4,
    settingsOnly: false,
    message: "Workspaces from classic cmux are open.",
  });
  expect(doneRoot.querySelector(".imm-classic-card")?.textContent).toContain("Imported 4 workspaces and settings");
  expect(doneRoot.querySelector(".imm-classic-card")?.textContent).toContain("Done");

  const { root: runningRoot } = await mount({
    phase: "classicRunning",
    progress: 0,
    workspaces: 0,
    settingsOnly: false,
    message: "cmux (classic) is open.",
  });
  expect(runningRoot.querySelector(".imm-classic-card")?.textContent).toContain("cmux (classic) is open.");
  expect(runningRoot.querySelector(".imm-classic-card button")?.textContent?.trim()).toBe("Import");
});

// In a Japanese app the import stage and its hand-off card read Japanese. Before, the rebuilt import stage
// (BrowserImportView) and the hand-off card were English literals that never reached the onboarding table.
test("the import stage and its hand-off card follow the app's language", async () => {
  const ja = createStrings(table, ["ja"]);
  const client = {
    call: async () => ({}) as never,
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  const payload: ImmersivePayload = {
    ...basePayload({ phase: "available", progress: 0, workspaces: 0, settingsOnly: false }),
    importerCanStart: true,
    handoffWait: { reason: "fullDiskAccess", placement: "otherDisplay" },
  };
  await act(async () => reactRoot.render(<ImmersiveOnboardingRoot client={client} initial={payload} strings={ja} />));
  expect(el.querySelector(".imm-card-title")?.textContent).toBe(ja.t("onboarding.immersive.import.titleClassic"));
  expect(el.querySelector(".imm-settings-wait-title")?.textContent).toBe("システム設定での操作をお待ちしています");
  expect(el.querySelector(".imm-settings-wait-detail")?.textContent).toBe(
    "「フルディスクアクセス」で cmux をオンにしてください。 もう一方のディスプレイで開きました。",
  );
  expect(el.querySelector(".imm-primary-full")?.textContent).toContain(ja.t("onboarding.immersive.import.selected"));
  expect(el.textContent).not.toMatch(/Import Selected|Skip for now|Waiting for you|I’m Done/);
});
