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
import { cloudV2PlaceOf, resetCloudV2Place, setCloudV2Mover } from "../cloudV2Place";
import { setHeaderState, resetHeaderStateForTests, type HeaderMoveTarget } from "../header/headerState";
import { useSessionInfoCloud } from "../hybrid/useSessionInfoCloud";
import { translate } from "../i18n";
import { setNativeHost } from "../native";
import type { MoveView, PlaceState } from "../place/placeModel";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { environmentSection } from "../session-info/native/environment";
import { runNativeSessionInfoAction } from "../session-info/native/host";
import { NativeInfoActions, type NativeSessionInfo as NativeSessionInfoModel } from "../session-info/native/model";
import { NativeSessionInfo } from "../session-info/native/NativeSessionInfo";
import { MachineChipView, type MachineChipActions, type MachineChipProps } from "./MachineChip";
import { machineMoveItems } from "./machineChipModel";
import { NativeError } from "../nativeError";
import { machineMenuEntries, sessionMachineMoves } from "./sessionMachineMoves";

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
  test("local chat with single Cloud machine shows clean Move to Cloud (no noisy hostname)", () => {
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
        label: "Move to Cloud",
        direction: "toCloud",
        targetKind: "cloud",
        group: "primary",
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

  test("local chat with default Cloud v2 and a single active Cloud machine shows clean Move to Cloud", () => {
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
        label: "Move to Cloud",
        direction: "toCloud",
        targetKind: "cloud",
        group: "primary",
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
        targetKind: "local",
        group: "primary",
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
        targetKind: "local",
        group: "primary",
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
        targetKind: "local",
        group: "primary",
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

  test("1-click Move to Cloud for single Cloud target dispatches existing moveTo transport", async () => {
    const { calls, actions } = recorder();
    const targets: HeaderMoveTarget[] = [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }];
    await drawRow({ machine: { kind: "local", name: "studio-mac" }, targets }, actions);
    await openMenu();

    expect(menuItemTexts()).toEqual(["Move to Cloud"]);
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
    expect(menuItemTexts()).toContain("Move to Cloud");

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
    expect(menuItemTexts()).toEqual(["Move to Cloud"]);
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
    expect(localEntries.map((entry) => entry.label)).toEqual(["Move to Cloud"]);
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

describe("Wave 308B v2 regression coverage (Findings 1–5 + polish)", () => {
  test("Finding 1: cloudV2PlaceOf and useSessionInfoCloud never overwrite non-bridge remote/SSH/Cloud chats to local", async () => {
    setCloudV2Mover({
      on: () => true,
      move: async () => true,
      policy: async () => undefined,
    });
    // Non-bridge remote chat with no app place stays undefined (never synthesized as { mode: 'local', at: 'local' }).
    expect(cloudV2PlaceOf(undefined, "ssh-1", true, { onBridge: false, remote: true })).toBeUndefined();
    const appRemotePlace: PlaceState = { mode: "cloud", at: "cloud", cloudName: "build-box" };
    expect(cloudV2PlaceOf(appRemotePlace, "ssh-1", true, { onBridge: false, remote: true })).toEqual(appRemotePlace);

    // useSessionInfoCloud returns undefined for a non-bridge remote chat, so no spurious Move to Local appears.
    let observed: ReturnType<typeof useSessionInfoCloud> = undefined;
    function Probe() {
      observed = useSessionInfoCloud("ssh-1", undefined, { onBridge: false, remote: true });
      return null;
    }
    root = createRoot(installDom());
    await act(async () => root!.render(<Probe />));
    await settle();
    expect(observed).toBeUndefined();
  });

  test("Finding 2: SSH targets do not hide Cloud v2 Move to Cloud; cloudEnabled gates cloud targets; retrying suppresses targets", () => {
    // SSH target + Cloud v2 active -> both SSH target and default Move to Cloud appear.
    const withSshAndCloudV2 = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [{ id: "ssh-build", label: "build-box", kind: "ssh" }],
        cloudMachines: [{ id: "m1", name: "cloud-home", stage: "ready" }],
        choices: { modes: ["local", "cloud"], pin: "local" },
        cloudEnabled: true,
      },
      translate,
    );
    expect(withSshAndCloudV2.map((item) => ({ id: item.id, label: item.label, group: item.group }))).toEqual([
      { id: "move-cloud", label: "Move to Cloud", group: "primary" },
      { id: "move-remote:ssh-build", label: "Move to build-box", group: "remote" },
    ]);

    // P0: An SSH machine sharing a display name with the single Cloud machine must NOT hide the Cloud move
    // and must NEVER be mislabeled "Move to Cloud (leo-home)".
    const sshSameNameAsCloud = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [{ id: "peer:leo-home", label: "leo-home", kind: "ssh" }],
        cloudMachines: [{ id: "m1", name: "leo-home", stage: "ready" }],
        choices: { modes: ["local", "cloud"], pin: "local" },
        cloudEnabled: true,
      },
      translate,
    );
    expect(
      sshSameNameAsCloud.map((item) => ({
        id: item.id,
        runKind: item.runKind,
        label: item.label,
        group: item.group,
      })),
    ).toEqual([
      { id: "move-cloud", runKind: "place-cloud", label: "Move to Cloud", group: "primary" },
      { id: "move-remote:peer:leo-home", runKind: "target", label: "Move to leo-home", group: "remote" },
    ]);

    // A Cloud target with the same display name but a DIFFERENT stable ID also keeps both moves.
    const cloudSameNameDiffId = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: ["move"],
        offloadReasons: {},
        targets: [{ id: "m2", label: "leo-home", kind: "cloud" }],
        cloudMachines: [{ id: "m1", name: "leo-home", stage: "ready" }],
        cloudEnabled: true,
      },
      translate,
    );
    expect(cloudSameNameDiffId.map((item) => item.id)).toEqual(["move-cloud:m2", "move-cloud"]);

    // Deduplicates ONLY when an explicit Cloud target matches the single Cloud machine's stable ID or registry ID.
    const dedupedById = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [{ id: "m1", label: "cloud-home", kind: "cloud" }],
        cloudMachines: [{ id: "m1", name: "cloud-home", stage: "ready" }],
        choices: { modes: ["local", "cloud"], pin: "local" },
        cloudEnabled: true,
      },
      translate,
    );
    expect(dedupedById.map((item) => item.id)).toEqual(["move-cloud:m1"]);

    const dedupedByRegistryId = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: ["move"],
        offloadReasons: {},
        targets: [{ id: "reg-1", label: "cloud-home", kind: "cloud" }],
        cloudMachines: [{ id: "m1", name: "cloud-home", stage: "ready", cloudRegistryId: "reg-1" }],
        cloudEnabled: true,
      },
      translate,
    );
    expect(dedupedByRegistryId.map((item) => item.id)).toEqual(["move-cloud:reg-1"]);

    // With cloudEnabled: false, cloud targets are hidden while SSH targets remain.
    const cloudOff = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: ["move"],
        offloadReasons: {},
        targets: [
          { id: "cloud-1", label: "cloud-home", kind: "cloud" },
          { id: "ssh-1", label: "build-box", kind: "ssh" },
        ],
        cloudEnabled: false,
      },
      translate,
    );
    expect(cloudOff.map((item) => ({ id: item.id, label: item.label, group: item.group }))).toEqual([
      { id: "move-remote:ssh-1", label: "Move to build-box", group: "remote" },
    ]);

    // While retrying a failed move (and not moving), remote targets are suppressed so Retry stands alone.
    const retrying = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: true,
        offloads: ["move"],
        offloadReasons: {},
        targets: [{ id: "ssh-1", label: "build-box", kind: "ssh" }],
        cloudEnabled: true,
      },
      translate,
    );
    expect(retrying).toEqual([]);
  });

  test("Finding 3: a prior completed or cancelled place.move never shadows inlineMoveError", async () => {
    const { actions } = recorder();
    const completedMove: PlaceState = {
      mode: "local",
      at: "local",
      move: { ...MOVING_TO_CLOUD, state: "live", canCancel: false, canRetry: false },
    };
    root = createRoot(installDom());
    await act(async () =>
      root!.render(
        <MachineChipView
          trigger="row"
          machine={{ kind: "local", name: "studio-mac" }}
          place={completedMove}
          targets={[{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }]}
          actions={actions}
          moveError="Peer rejected the move."
        />,
      ),
    );
    await settle();
    await openMenu();
    expect(document.querySelector(".acpmux-machine-menu-failed-head")?.textContent).toBe("Peer rejected the move.");
  });

  test("Finding 4: NativeSessionInfo refreshes on open and marks machine row working + disables menu while move is in flight", async () => {
    let resolveMove: (() => void) | undefined;
    const calls: Array<{ method: string; params: unknown }> = [];
    const published: NativeSessionInfoModel[] = [];
    setNativeHost(async (method, params) => {
      calls.push({ method, params });
      if (method === "pane.sessionInfo") {
        const info = (params as { info?: NativeSessionInfoModel }).info;
        if (info) published.push(info);
        return {};
      }
      if (method === "pane.moveToMachine") {
        await new Promise<void>((resolve) => {
          resolveMove = resolve;
        });
        return { ran: true, completed: true };
      }
      if (method === "cloudMachine.list") return { signedIn: true, loaded: true, machines: [] };
      return {};
    });
    setHeaderState({
      version: 1,
      moveTargets: [{ id: "peer:cloud-home", label: "cloud-home", kind: "cloud" }],
    });

    root = createRoot(installDom());
    await act(async () =>
      root!.render(
        <NativeSessionInfo
          shown
          width={320}
          top={28}
          side={0}
          label="Session Info"
          summary={{ sessionId: "sess-native", hostKind: "local", cwd: "/Users/demo/Projects/cmux" }}
          machineName="studio-mac"
          links={[]}
          produced={[]}
          artifacts={0}
          documents={[]}
          rows={[]}
          agents={[]}
          waiting={new Set()}
          statuses={{}}
          processes={[]}
          listed
          transcriptTasks={[]}
          agentSide={[]}
          sessions={[]}
          workflows={[]}
        />,
      ),
    );
    await settle();

    // Opening native Session Info refreshes pane.tabState and cloudMachine.list.
    expect(calls).toContainEqual({ method: "pane.tabState", params: { refresh: true } });
    expect(calls.some((call) => call.method === "cloudMachine.list")).toBe(true);

    const initialMachine = published
      .at(-1)
      ?.sections.find((s) => s.id === "environment")
      ?.rows.find((r) => r.id === "machine");
    expect(initialMachine?.working).toBeUndefined();
    expect(initialMachine?.menu?.map((m) => ({ label: m.label, disabled: m.disabled === true }))).toEqual([
      { label: "Move to Cloud", disabled: false },
    ]);

    // Trigger the native menu action while pane.moveToMachine remains pending.
    const moveActionId = initialMachine!.menu![0]!.action;
    await act(async () => {
      runNativeSessionInfoAction({ id: moveActionId });
    });
    await settle();

    const busyMachine = published
      .at(-1)
      ?.sections.find((s) => s.id === "environment")
      ?.rows.find((r) => r.id === "machine");
    expect(busyMachine?.working).toBe(true);
    expect(busyMachine?.trailing).toBe(translate("machineChip.state.switching"));
    expect(busyMachine?.menu?.map((m) => ({ label: m.label, disabled: m.disabled === true }))).toEqual([
      { label: "Move to Cloud", disabled: true },
    ]);

    // Settling clears the pending busy state and re-enables the row.
    await act(async () => {
      resolveMove?.();
    });
    await settle();

    const settledMachine = published
      .at(-1)
      ?.sections.find((s) => s.id === "environment")
      ?.rows.find((r) => r.id === "machine");
    expect(settledMachine?.working).toBeUndefined();
    expect(settledMachine?.trailing).toBe(translate("composer.envLocal"));
    expect(settledMachine?.menu?.[0]?.disabled).toBeUndefined();
  });

  test("Finding 5 & polish: legacy Runs On never resurrects, Remote Control stays, and unstarted chat shows OS-neutral Local", async () => {
    root = createRoot(installDom());
    await act(async () =>
      root!.render(
        <EnvironmentSection
          summary={{ sessionId: "sess-1", hostKind: "local", cwd: "/Users/demo/Projects/cmux" }}
          machineName="studio-mac"
          cloud={{
            view: { lit: false, pin: "local", at: "local", used: 0, total: 0 },
            setPin: () => undefined,
          }}
          remoteControl={{ on: true, set: () => undefined }}
        />,
      ),
    );
    await settle();
    expect(document.querySelector('[data-testid="session-info-runs-on"]')).toBeNull();
    expect(document.body.textContent).toContain(translate("sessionInfo.environment.remoteControl"));

    // Native environmentSection also never emits legacy runsOn and preserves Remote Control.
    const native = environmentSection(
      {
        summary: { sessionId: "sess-1", hostKind: "local", cwd: "/Users/demo/Projects/cmux" },
        machineName: "studio-mac",
        cloud: {
          view: { lit: false, pin: "local", at: "local", used: 0, total: 0 },
          setPin: () => undefined,
        },
        remoteControl: { on: true, set: () => undefined },
      },
      new NativeInfoActions(),
      translate,
    );
    expect(native?.rows.some((r) => r.id === "runsOn")).toBe(false);
    expect(native?.rows.some((r) => r.id === "remoteControl")).toBe(true);

    // Unstarted chat (no sessionId) renders OS-neutral "Local" rather than "This Mac".
    await act(async () => root!.render(<EnvironmentSection machineName="studio-mac" />));
    await settle();
    expect(document.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(
      translate("composer.envLocal"),
    );
  });

  test("Greptile P1: immediate acceptance reply ({ ran: true }) keeps web and native move controls pending until host completion/failure", async () => {
    // 1. Unit level: sessionMachineMoves must NOT call onSettled on an immediate acceptance reply without completed: true.
    let started = 0;
    let settled = 0;
    const moves = sessionMachineMoves("sess-p1", undefined, async () => ({ ran: true }), {
      onStart: () => {
        started += 1;
      },
      onSettled: () => {
        settled += 1;
      },
    });
    moves.moveTo("peer:cloud-box");
    await settle();
    expect(started).toBe(1);
    expect(settled).toBe(0);

    // 2. NativeSessionInfo: immediate { ran: true } keeps row working and menu disabled until machine changes.
    const published: NativeSessionInfoModel[] = [];
    setNativeHost(async (method, params) => {
      if (method === "pane.sessionInfo") {
        const info = (params as { info?: NativeSessionInfoModel }).info;
        if (info) published.push(info);
        return {};
      }
      if (method === "pane.moveToMachine") return { ran: true };
      if (method === "cloudMachine.list") return { signedIn: true, loaded: true, machines: [] };
      return {};
    });
    setHeaderState({
      version: 1,
      moveTargets: [{ id: "peer:cloud-box", label: "cloud-box", kind: "ssh" }],
    });
    root = createRoot(installDom());
    const renderNative = (peer?: string) => (
      <NativeSessionInfo
        shown
        width={320}
        top={28}
        side={0}
        label="Session Info"
        summary={{
          sessionId: "sess-p1",
          hostKind: "local",
          ...(peer ? { peer } : {}),
          cwd: "/Users/demo/Projects/cmux",
        }}
        peerKinds={peer ? { [peer]: "ssh" } : undefined}
        machineName="studio-mac"
        links={[]}
        produced={[]}
        artifacts={0}
        documents={[]}
        rows={[]}
        agents={[]}
        waiting={new Set()}
        statuses={{}}
        processes={[]}
        listed
        transcriptTasks={[]}
        agentSide={[]}
        sessions={[]}
        workflows={[]}
      />
    );
    await act(async () => root!.render(renderNative()));
    await settle();
    const before = published
      .at(-1)
      ?.sections.find((s) => s.id === "environment")
      ?.rows.find((r) => r.id === "machine");
    const actionId = before!.menu![0]!.action;

    // Trigger move: pane.moveToMachine resolves immediately with { ran: true } (work still unfinished).
    await act(async () => {
      runNativeSessionInfoAction({ id: actionId });
    });
    await settle();

    const stillPending = published
      .at(-1)
      ?.sections.find((s) => s.id === "environment")
      ?.rows.find((r) => r.id === "machine");
    expect(stillPending?.working).toBe(true);
    expect(stillPending?.menu?.every((m) => m.disabled === true)).toBe(true);

    // Once the host moves the chat to cloud-box, pending clears and Move to Local is enabled.
    setHeaderState({
      version: 2,
      moveTargets: [{ id: "local", label: "", kind: "local" }],
    });
    await act(async () => root!.render(renderNative("cloud-box")));
    await settle();
    const moved = published
      .at(-1)
      ?.sections.find((s) => s.id === "environment")
      ?.rows.find((r) => r.id === "machine");
    expect(moved?.working).toBeUndefined();
    expect(moved?.menu?.map((m) => ({ label: m.label, disabled: m.disabled === true }))).toEqual([
      { label: "Move to Local", disabled: false },
    ]);
  });

  test("Greptile P2: unrecognized move errors show localized fallback and never expose internal action names", async () => {
    const errors: string[] = [];
    const said: string[] = [];
    const origWarn = console.warn;
    console.warn = () => undefined;
    try {
      const moves = sessionMachineMoves(
        "sess-p2",
        (text) => said.push(text),
        async () => {
          throw new Error("The app did not run cloudMove.");
        },
        { onError: (message) => errors.push(message) },
      );
      moves.move("move");
      await settle();

      const expectedFallback = translate("composer.offloadNotRun", { action: translate("composer.moveToCloud") });
      expect(errors).toEqual([expectedFallback]);
      expect(said).toEqual([expectedFallback]);
      expect(errors[0]).not.toContain("cloudMove");

      // Safe host refusal (NativeError code "unavailable" with details.reason) still surfaces its safe wording.
      const safeErrors: string[] = [];
      const safeMoves = sessionMachineMoves(
        "sess-p2",
        undefined,
        async () => {
          throw new NativeError({
            code: "unavailable",
            userMessage: "Send a first message, then move this chat.",
            details: { reason: "Send a first message, then move this chat." },
            origin: "native",
          });
        },
        { onError: (message) => safeErrors.push(message) },
      );
      safeMoves.move("move");
      await settle();
      expect(safeErrors).toEqual(["Send a first message, then move this chat."]);
    } finally {
      console.warn = origWarn;
    }
  });
});

describe("Wave 345A: Cloud vs Remote/Mesh/SSH machine labeling", () => {
  const REMOTE_MACHINE_TARGETS: HeaderMoveTarget[] = [
    { id: "peer:workstation-1", label: "workstation-1", kind: "ssh" },
    { id: "peer:build-server-1", label: "build-server-1", kind: "ssh" },
    { id: "peer:lab-mini-1", label: "lab-mini-1", kind: "ssh" },
    { id: "peer:gpu-box-4", label: "gpu-box-4", kind: "ssh" },
    { id: "peer:mesh-node-2", label: "mesh-node-2", kind: "ssh" },
  ];

  test("Remote/Mesh/SSH targets render Move to <name> under Remote group and NEVER Move to Cloud (...)", () => {
    const items = machineMoveItems(
      {
        where: { kind: "local", name: "studio-mac" },
        moving: false,
        retrying: false,
        offloads: ["move"],
        offloadReasons: {},
        targets: REMOTE_MACHINE_TARGETS,
        cloudMachines: [{ id: "m1", name: "cloud-home", stage: "ready" }],
        cloudEnabled: true,
      },
      translate,
    );

    expect(
      items.map((item) => ({ id: item.id, label: item.label, targetKind: item.targetKind, group: item.group })),
    ).toEqual([
      { id: "move-cloud", label: "Move to Cloud", targetKind: "cloud", group: "primary" },
      { id: "move-remote:peer:workstation-1", label: "Move to workstation-1", targetKind: "ssh", group: "remote" },
      { id: "move-remote:peer:build-server-1", label: "Move to build-server-1", targetKind: "ssh", group: "remote" },
      { id: "move-remote:peer:lab-mini-1", label: "Move to lab-mini-1", targetKind: "ssh", group: "remote" },
      { id: "move-remote:peer:gpu-box-4", label: "Move to gpu-box-4", targetKind: "ssh", group: "remote" },
      {
        id: "move-remote:peer:mesh-node-2",
        label: "Move to mesh-node-2",
        targetKind: "ssh",
        group: "remote",
      },
    ]);

    for (const remoteItem of items.filter((item) => item.targetKind === "ssh")) {
      expect(remoteItem.label).not.toContain("Cloud");
    }
  });

  test("web dropdown separates Move to Cloud from Remote group with Move to <name> rows", async () => {
    const { calls, actions } = recorder();
    root = createRoot(installDom());
    await act(async () =>
      root!.render(
        <MachineChipView
          trigger="row"
          machine={{ kind: "local", name: "studio-mac" }}
          offloads={["move"]}
          targets={REMOTE_MACHINE_TARGETS}
          actions={actions}
        />,
      ),
    );
    await settle();
    await openMenu();

    expect(menuItemTexts()).toEqual([
      "Move to Cloud",
      "Move to workstation-1",
      "Move to build-server-1",
      "Move to lab-mini-1",
      "Move to gpu-box-4",
      "Move to mesh-node-2",
    ]);
    expect(document.querySelector(".acpmux-machine-menu .ui-separator")).not.toBeNull();
    expect(document.querySelector(".acpmux-machine-menu .ui-menu-group-label")?.textContent).toBe("Remote");

    // Clicking a Remote machine dispatches moveTo with its peer target id.
    const workstation = document.querySelector<HTMLElement>('[data-value="machine-move-remote:peer:workstation-1"]')!;
    await act(async () => workstation.click());
    await settle();
    expect(calls.moveTo).toEqual(["peer:workstation-1"]);
  });

  test("native machineMenuEntries puts Move to Cloud first, then separator + Remote header + Move to <name>, and Move to Local when remote", () => {
    const { calls, actions } = recorder();
    const localEntries = machineMenuEntries(
      {
        onCloud: false,
        where: { kind: "local", name: "studio-mac" },
        place: undefined,
        offloads: ["move"],
        offloadReasons: {},
        targets: REMOTE_MACHINE_TARGETS,
        actions,
      },
      translate,
    );
    expect(
      localEntries.map((entry) => ({
        label: entry.label,
        symbol: entry.symbol,
        separatorBefore: entry.separatorBefore,
        sectionTitle: entry.sectionTitle,
      })),
    ).toEqual([
      { label: "Move to Cloud", symbol: "icloud.and.arrow.up", separatorBefore: undefined, sectionTitle: undefined },
      { label: "Move to workstation-1", symbol: "server.rack", separatorBefore: true, sectionTitle: "Remote" },
      { label: "Move to build-server-1", symbol: "server.rack", separatorBefore: undefined, sectionTitle: undefined },
      { label: "Move to lab-mini-1", symbol: "server.rack", separatorBefore: undefined, sectionTitle: undefined },
      { label: "Move to gpu-box-4", symbol: "server.rack", separatorBefore: undefined, sectionTitle: undefined },
      {
        label: "Move to mesh-node-2",
        symbol: "server.rack",
        separatorBefore: undefined,
        sectionTitle: undefined,
      },
    ]);

    // On a Remote/SSH machine: Move to Local first, then separator + Remote group for other peers.
    const remoteEntries = machineMenuEntries(
      {
        onCloud: false,
        where: { kind: "ssh", name: "workstation-1" },
        place: undefined,
        offloads: [],
        offloadReasons: {},
        targets: [{ id: "local", label: "", kind: "local" }, ...REMOTE_MACHINE_TARGETS],
        actions,
        localName: "studio-mac",
      },
      translate,
    );
    expect(remoteEntries.map((entry) => entry.label)).toEqual([
      "Move to Local",
      "Move to build-server-1",
      "Move to lab-mini-1",
      "Move to gpu-box-4",
      "Move to mesh-node-2",
    ]);
    expect(remoteEntries[0]?.symbol).toBe("laptopcomputer");
    expect(remoteEntries[1]?.separatorBefore).toBe(true);
    expect(remoteEntries[1]?.sectionTitle).toBe("Remote");

    remoteEntries[0]!.run();
    remoteEntries[1]!.run();
    expect(calls.moveTo).toEqual(["local", "peer:build-server-1"]);
  });

  test("moving from one Cloud machine to another Cloud machine names the target Cloud machine", () => {
    const items = machineMoveItems(
      {
        where: { kind: "cloud", name: "cloud-home" },
        moving: false,
        retrying: false,
        offloads: [],
        offloadReasons: {},
        targets: [
          { id: "local", label: "", kind: "local" },
          { id: "cloud-2", label: "team-home", kind: "cloud" },
        ],
        cloudEnabled: true,
      },
      translate,
    );
    expect(items.map((item) => ({ label: item.label, targetKind: item.targetKind, group: item.group }))).toEqual([
      { label: "Move to Local", targetKind: "local", group: "primary" },
      { label: "Move to Cloud (team-home)", targetKind: "cloud", group: "primary" },
    ]);
  });

  test("native machineMenuEntries separates moveError and Cloud gate from the Remote section", () => {
    const { actions } = recorder();
    const entries = machineMenuEntries(
      {
        onCloud: false,
        where: { kind: "local", name: "studio-mac" },
        place: undefined,
        offloads: [],
        offloadReasons: {},
        targets: REMOTE_MACHINE_TARGETS.slice(0, 2),
        actions,
        choices: {
          modes: ["local", "cloud"],
          pin: "local",
          blocked: { why: "signed-out" },
          setPin: () => undefined,
        },
        moveError: "Peer rejected the move.",
      },
      translate,
    );

    const remoteFirst = entries.find((entry) => entry.id === "move-remote:peer:workstation-1");
    const failed = entries.find((entry) => entry.id === "failed");
    const gate = entries.find((entry) => entry.id === "place-gate:signed-out");
    expect(remoteFirst?.sectionTitle).toBe("Remote");
    expect(remoteFirst?.separatorBefore).toBe(true);
    expect(failed?.label).toBe("Peer rejected the move.");
    expect(failed?.separatorBefore).toBe(true);
    expect(gate?.separatorBefore).toBe(true);
  });
});
