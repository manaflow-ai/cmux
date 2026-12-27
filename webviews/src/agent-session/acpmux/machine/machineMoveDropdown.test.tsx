// l10n-allow-file: test fixture machine names and error strings, not shipped UI.
// Wave 308B: 1-click bidirectional `Move to Cloud` / `Move to Local` in Session Info's top-right
// machine dropdown (both web `EnvironmentSection`/`MachineRowMenu`/`MachineChipView` and native
// `machineMenuEntries`/`environmentSection`). Verifies both directions, single & multiple Cloud
// Homes, disabled/loading/error states, and zero legacy "autocloud" or "Move to This Mac" leakage.
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { setCloudMachinesForTest } from "../cloudMachines";
import { resetCloudV2Place, setCloudV2Mover } from "../cloudV2Place";
import { setHeaderState, resetHeaderStateForTests, type HeaderMoveTarget } from "../header/headerState";
import { translate } from "../i18n";
import { setNativeHost } from "../native";
import type { MoveView, PlaceState } from "../place/placeModel";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { environmentSection } from "../session-info/native/environment";
import { NativeInfoActions } from "../session-info/native/model";
import { MachineChipView, type MachineChipActions, type MachineChipProps } from "./MachineChip";
import { machineMoveItems } from "./machineChipModel";
import { machineMenuEntries } from "./sessionMachineMoves";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  const cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame,
    cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  root = undefined;
  setCloudMachinesForTest([]);
  resetCloudV2Place();
  resetHeaderStateForTests();
  setNativeHost(undefined);
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

function recorder(): {
  calls: { move: string[]; moveTo: string[]; cancel: number; retry: number; pins: string[] };
  actions: MachineChipActions;
} {
  const calls = { move: [] as string[], moveTo: [] as string[], cancel: 0, retry: 0, pins: [] as string[] };
  return {
    calls,
    actions: {
      move: (kind) => void calls.move.push(kind),
      moveTo: (id) => void calls.moveTo.push(id),
      cancel: () => void (calls.cancel += 1),
      retry: () => void (calls.retry += 1),
    },
  };
}

async function openMenu() {
  const button = document.querySelector<HTMLButtonElement>('button[data-menu="Machine"]')!;
  await act(async () => button.click());
  await settle();
  await settle();
}

function menuItemTexts(): string[] {
  return [...document.querySelectorAll<HTMLElement>('.acpmux-machine-menu [role="menuitem"]')].map(
    (item) => item.querySelector(".acpmux-machine-menu-row-name")?.textContent ?? item.textContent ?? "",
  );
}

const MOVING_TO_CLOUD: MoveView = {
  session: "s1",
  direction: "toCloud",
  trigger: "person",
  from: "studio-mac",
  to: "cloud-home",
  state: "moving",
  step: "sync",
  stepIndex: 3,
  stepCount: 8,
  startedMs: 1000,
  elapsedMs: 1500,
  budgetMs: 10_000,
  overBudget: false,
  canCancel: true,
  finishing: false,
  runsAt: "local",
  carries: [],
  interruptsTurn: false,
  canRetry: false,
};

describe("machineMoveItems pure model", () => {
  test("local chat with single Cloud Home shows Move to Cloud (cloud-home)", () => {
    const items = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }],
        cloudEnabled: true,
      },
      translate,
    );
    expect(items).toEqual([
      {
        id: "move-cloud:peer:cloud-home",
        label: "Move to Cloud (cloud-home)",
        direction: "toCloud",
        runKind: "target",
        targetId: "peer:cloud-home",
      },
    ]);
  });

  test("local chat with multiple Cloud Homes lists each cleanly as Move to Cloud (<name>)", () => {
    const items = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [
          { id: "peer:cloud-home", label: "cloud-home", kind: "cloud", status: "room for 4" },
          { id: "peer:team-home", label: "team-home", kind: "cloud" },
        ],
        cloudEnabled: true,
      },
      translate,
    );
    expect(items.map((item) => item.label)).toEqual(["Move to Cloud (cloud-home)", "Move to Cloud (team-home)"]);
    expect(items[0]?.subtitle).toBe("room for 4");
  });

  test("local chat with default Cloud v2 and a single active Cloud machine shows Move to Cloud (cloud-home)", () => {
    const items = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [],
        cloudMachines: [{ id: "m1", name: "cloud-home", stage: "ready" }],
        choices: { modes: ["local", "auto", "cloud"], pin: "local" },
        cloudEnabled: true,
      },
      translate,
    );
    expect(items).toEqual([
      {
        id: "move-cloud",
        label: "Move to Cloud (cloud-home)",
        direction: "toCloud",
        runKind: "place-cloud",
      },
    ]);
  });

  test("local chat with default Cloud v2 and zero or multiple Cloud machines shows plain Move to Cloud", () => {
    const zero = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: ["move"],
        offloadReasons: {},
        targets: [],
        cloudMachines: [],
        cloudEnabled: true,
      },
      translate,
    );
    expect(zero.map((i) => i.label)).toEqual(["Move to Cloud"]);

    const many = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: ["move"],
        offloadReasons: {},
        targets: [],
        cloudMachines: [
          { id: "m1", name: "cloud-home", stage: "ready" },
          { id: "m2", name: "work-home", stage: "ready" },
        ],
        cloudEnabled: true,
      },
      translate,
    );
    expect(many.map((i) => i.label)).toEqual(["Move to Cloud"]);
  });

  test("remote/Cloud chat shows direct symmetric Move to Local (never Move to This Mac or Bring Back Local)", () => {
    const viaTarget = machineMoveItems(
      {
        where: { kind: "cloud", name: "cloud-home" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [{ id: "local", label: "", kind: "local" }],
        cloudEnabled: true,
      },
      translate,
    );
    expect(viaTarget).toEqual([
      {
        id: "move-local",
        label: "Move to Local",
        direction: "toLocal",
        runKind: "target",
        targetId: "local",
      },
    ]);

    const viaCloudV2 = machineMoveItems(
      {
        where: { kind: "cloud", name: "cloud-home" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [],
        choices: { modes: ["local", "auto", "cloud"], pin: "cloud" },
        cloudEnabled: true,
      },
      translate,
    );
    expect(viaCloudV2).toEqual([
      {
        id: "move-local",
        label: "Move to Local",
        direction: "toLocal",
        runKind: "place-local",
      },
    ]);

    const viaBringBack = machineMoveItems(
      {
        where: { kind: "ssh", name: "cloud-home" },
        moving: false,
        retrying: false,
        offloads: ["bringBack"],
        offloadReasons: {},
        targets: [],
        cloudEnabled: true,
      },
      translate,
    );
    expect(viaBringBack).toEqual([
      {
        id: "move-local",
        label: "Move to Local",
        direction: "toLocal",
        runKind: "offload-bringBack",
      },
    ]);
  });
});

describe("Session Info top-right machine dropdown (web component)", () => {
  async function drawRow(props: Omit<MachineChipProps, "trigger" | "actions">, actions: MachineChipActions) {
    if (!dom) root = createRoot(installDom());
    await act(async () => root!.render(<MachineChipView {...props} trigger="row" actions={actions} />));
    await settle();
  }

  test("1-click Move to Cloud (cloud-home) dispatches existing moveTo transport", async () => {
    const { calls, actions } = recorder();
    const targets: HeaderMoveTarget[] = [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }];
    await drawRow({ machine: { kind: "local", name: "studio-mac" }, targets }, actions);
    await openMenu();

    expect(menuItemTexts()).toEqual(["Move to Cloud (cloud-home)"]);
    const item = document.querySelector<HTMLElement>('[data-value="machine-move-cloud:peer:cloud-home"]')!;
    await act(async () => item.click());
    await settle();
    expect(calls.moveTo).toEqual(["peer:cloud-home"]);
  });

  test("1-click Move to Local on a remote/Cloud chat dispatches moveTo('local') directly at top level", async () => {
    const { calls, actions } = recorder();
    const targets: HeaderMoveTarget[] = [{ id: "local", label: "", kind: "local" }];
    await drawRow({ machine: { kind: "cloud", name: "cloud-home" }, targets }, actions);
    await openMenu();

    // Direct top-level item, never inside a submenu, never "Move to This Mac" or "Bring Back Local".
    expect(menuItemTexts()).toEqual(["Move to Local"]);
    expect(document.querySelector(".acpmux-machine-menu")?.textContent).not.toContain("This Mac");
    expect(document.querySelector(".acpmux-machine-menu")?.textContent).not.toContain("Bring Back");
    const item = document.querySelector<HTMLElement>('[data-value="machine-move-local"]')!;
    await act(async () => item.click());
    await settle();
    expect(calls.moveTo).toEqual(["local"]);
  });

  test("loading state shows busy dot, disables move action, and exposes Cancel when cancellable", async () => {
    const { calls, actions } = recorder();
    const place: PlaceState = { mode: "local", at: "local", move: MOVING_TO_CLOUD };
    await drawRow(
      {
        machine: { kind: "local", name: "studio-mac" },
        place,
        targets: [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }],
      },
      actions,
    );

    const button = document.querySelector<HTMLButtonElement>('button[data-menu="Machine"]')!;
    expect(button.querySelector(".acpmux-machine-chip-dot")?.getAttribute("data-dot")).toBe("busy");

    await openMenu();
    const moveItem = document.querySelector<HTMLElement>('[data-value="machine-move-cloud:peer:cloud-home"]')!;
    expect(moveItem.getAttribute("aria-disabled")).toBe("true");
    const cancel = document.querySelector<HTMLElement>('[data-value="machine-cancel-move"]')!;
    expect(cancel.textContent).toBe("Cancel move to cloud-home");
    await act(async () => cancel.click());
    await settle();
    expect(calls.cancel).toBe(1);
  });

  test("error state renders failure message and Retry, and inline RPC rejection surfaces in menu", async () => {
    const { calls, actions } = recorder();
    const failedPlace: PlaceState = {
      mode: "local",
      at: "local",
      move: {
        ...MOVING_TO_CLOUD,
        state: "failed",
        canCancel: false,
        canRetry: true,
        reason: "target host unreachable",
      },
    };
    await drawRow({ machine: { kind: "local", name: "studio-mac" }, place: failedPlace, offloads: ["move"] }, actions);
    await openMenu();

    expect(document.querySelector(".acpmux-machine-menu-failed-head")?.textContent).toContain(
      "target host unreachable",
    );
    const retry = document.querySelector<HTMLElement>('[data-value="machine-retry-move"]')!;
    await act(async () => retry.click());
    await settle();
    expect(calls.retry).toBe(1);

    // Inline RPC error (e.g. pane.moveToMachine rejection when place.move is absent) also renders cleanly.
    await drawRow(
      {
        machine: { kind: "local", name: "studio-mac" },
        targets: [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }],
        moveError: "This chat cannot move right now.",
      },
      actions,
    );
    await openMenu();
    expect(document.querySelector(".acpmux-machine-menu-failed-head")?.textContent).toBe(
      "This chat cannot move right now.",
    );
  });

  test("EnvironmentSection wires MachineRowMenu end-to-end with pane.moveToMachine and zero AutoCloud leakage", async () => {
    const calls: Array<{ method: string; params: unknown }> = [];
    setNativeHost(async (method, params) => {
      calls.push({ method, params });
      if (method === "pane.moveToMachine") return { ran: true };
      return {};
    });
    setHeaderState({
      version: 1,
      moveTargets: [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }],
    });
    setCloudMachinesForTest([{ id: "m1", name: "cloud-home", stage: "ready" }]);

    root = createRoot(installDom());
    await act(async () =>
      root!.render(
        <EnvironmentSection
          summary={{ sessionId: "sess-1", hostKind: "local", cwd: "/Users/demo/Projects/cmux" }}
          machineName="studio-mac"
          cloud={{
            view: { lit: false, pin: "auto", at: "local", used: 0, total: 0 },
            setPin: () => undefined,
            modes: ["local", "auto", "cloud"],
            blocked: { why: "no-plan" },
          }}
        />,
      ),
    );
    await settle();

    // Check closed state has zero "autocloud" leakage anywhere in EnvironmentSection.
    expect(document.body.textContent?.toLowerCase()).not.toContain("autocloud");

    await openMenu();
    const menuText = document.querySelector(".acpmux-machine-menu")?.textContent ?? "";
    expect(menuText.toLowerCase()).not.toContain("autocloud");
    expect(menuItemTexts()).toContain("Move to Cloud (cloud-home)");

    const moveItem = document.querySelector<HTMLElement>('[data-value="machine-move-cloud:peer:cloud-home"]')!;
    await act(async () => moveItem.click());
    await settle();
    expect(calls).toContainEqual({
      method: "pane.moveToMachine",
      params: { machine: "peer:cloud-home", session: "sess-1" },
    });
  });

  test("EnvironmentSection + Cloud v2 mover handles bidirectional Move to Cloud and Move to Local", async () => {
    const moved: Array<[string, string]> = [];
    setCloudV2Mover({
      on: () => true,
      move: async (kind, session) => {
        moved.push([kind, session]);
        return true;
      },
      policy: async () => undefined,
    });
    setCloudMachinesForTest([{ id: "m1", name: "cloud-home", stage: "ready" }]);

    root = createRoot(installDom());
    // 1. Local -> Cloud
    await act(async () =>
      root!.render(
        <EnvironmentSection
          summary={{ sessionId: "sess-local", hostKind: "local", cwd: "/Users/demo/Projects/cmux" }}
          machineName="studio-mac"
          cloud={{
            view: { lit: false, pin: "local", at: "local", used: 0, total: 0 },
            setPin: (pin) => {
              if (pin === "cloud") moved.push(["move", "sess-local"]);
            },
            modes: ["local", "cloud"],
          }}
        />,
      ),
    );
    await settle();
    await openMenu();
    expect(menuItemTexts()).toEqual(["Move to Cloud (cloud-home)"]);
    await act(async () => document.querySelector<HTMLElement>('[data-value="machine-move-cloud"]')!.click());
    await settle();
    expect(moved).toEqual([["move", "sess-local"]]);

    // 2. Cloud -> Local
    await act(async () =>
      root!.render(
        <EnvironmentSection
          summary={{
            sessionId: "sess-cloud",
            hostKind: "cloud",
            host: "cloud-home",
            cwd: "/home/cmux/cmux",
          }}
          machineName="studio-mac"
          cloud={{
            view: { lit: false, pin: "cloud", at: "cloud", used: 0, total: 0 },
            setPin: (pin) => {
              if (pin === "local") moved.push(["bringBack", "sess-cloud"]);
            },
            modes: ["local", "auto", "cloud"],
          }}
        />,
      ),
    );
    await settle();
    await openMenu();
    const menuText = document.querySelector(".acpmux-machine-menu")?.textContent ?? "";
    expect(menuText.toLowerCase()).not.toContain("autocloud");
    expect(menuText).not.toContain("This Mac");
    expect(menuItemTexts()).toEqual(["Move to Local"]);
    await act(async () => document.querySelector<HTMLElement>('[data-value="machine-move-local"]')!.click());
    await settle();
    expect(moved).toEqual([
      ["move", "sess-local"],
      ["bringBack", "sess-cloud"],
    ]);
  });
});

describe("Native Session Info machine menu entries", () => {
  test("zero AutoCloud leakage and symmetric Move to Cloud / Move to Local labels", () => {
    const { calls, actions } = recorder();
    const localEntries = machineMenuEntries(
      {
        onCloud: false,
        where: { kind: "local", name: "studio-mac" },
        place: undefined,
        offloads: [],
        offloadReasons: {},
        targets: [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }],
        actions,
        choices: { modes: ["local", "auto", "cloud"], pin: "auto", setPin: () => undefined },
      },
      translate,
    );
    expect(localEntries.map((entry) => entry.label)).toEqual(["Move to Cloud (cloud-home)"]);
    localEntries[0]!.run();
    expect(calls.moveTo).toEqual(["peer:cloud-home"]);

    const cloudEntries = machineMenuEntries(
      {
        onCloud: true,
        where: { kind: "cloud", name: "cloud-home" },
        place: undefined,
        offloads: ["bringBack"],
        offloadReasons: {},
        targets: [],
        actions,
        choices: { modes: ["local", "auto", "cloud"], pin: "cloud", setPin: () => undefined },
      },
      translate,
    );
    expect(cloudEntries.map((entry) => entry.label)).toEqual(["Move to Local"]);
    cloudEntries[0]!.run();
    expect(calls.move).toEqual(["bringBack"]);

    // Verify native environmentSection output also contains zero "autocloud" strings anywhere.
    const nativeSection = environmentSection(
      {
        summary: { sessionId: "s1", hostKind: "local", cwd: "/Users/demo/Projects/cmux" },
        machineName: "studio-mac",
        cloud: {
          view: { lit: false, pin: "auto", at: "local", used: 0, total: 0 },
          setPin: () => undefined,
          modes: ["local", "auto", "cloud"],
          blocked: { why: "signed-out" },
        },
        machineMenu: localEntries,
      },
      new NativeInfoActions(),
      translate,
    );
    const allNativeStrings = JSON.stringify(nativeSection?.rows ?? []);
    expect(allNativeStrings.toLowerCase()).not.toContain("autocloud");
  });
});
