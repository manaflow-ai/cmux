// The machine chip's menu as a person meets it (MachineChip.tsx), drawn in a DOM: what each state of
// the chat's place puts in the menu, and what the rows say. The words' model is machineChipModel.test.ts.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
import type { HeaderMoveTarget } from "../header/headerState";
import type { MoveView, PlaceState } from "../place/placeModel";
import { translate } from "../i18n";
import { setNativeHost } from "../native";
import { MachineChipView, type MachineChipActions, type MachineChipProps } from "./MachineChip";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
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
  await new Promise((resolve) => setTimeout(resolve, 0));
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

const MOVE: MoveView = {
  session: "s",
  direction: "toCloud",
  trigger: "person",
  from: "Studio",
  to: "Cloud",
  state: "moving",
  step: "machine",
  stepIndex: 1,
  stepCount: 8,
  startedMs: 0,
  elapsedMs: 0,
  budgetMs: 10_000,
  overBudget: false,
  canCancel: true,
  finishing: false,
  runsAt: "local",
  carries: [],
  interruptsTurn: false,
  canRetry: false,
};
const LOCAL: PlaceState = { mode: "local", at: "local" };

type Calls = { move: string[]; moveTo: string[]; cancel: number; retry: number };

function recorder(): { calls: Calls; actions: MachineChipActions } {
  const calls: Calls = { move: [], moveTo: [], cancel: 0, retry: 0 };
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

const chip = () => document.querySelector<HTMLButtonElement>('button[data-menu="Machine"]')!;
const dot = () => chip().querySelector(".acpmux-machine-chip-dot")?.getAttribute("data-dot") ?? null;
const row = (value: string) => document.querySelector<HTMLElement>(`[data-value="${value}"]`);
/// A choice of Session Info's chooser by its label (the kit's radio rows carry no data-value).
const choice = (label: string) =>
  [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')].find(
    (item) => item.querySelector(".ui-menu-label")?.textContent === label,
  );

async function draw(props: Omit<MachineChipProps, "actions">, actions: MachineChipActions = recorder().actions) {
  if (!root) {
    const container = installDom();
    setCloudMachinesForTestAccount(true);
    await act(async () => {
      root = createRoot(container);
    });
  }
  await act(async () => root!.render(<MachineChipView {...props} actions={actions} />));
  await settle();
}

async function open() {
  await act(async () => chip().click());
  await settle();
  await settle();
}

/// Moves the pointer onto `element` and waits out the tooltip's open delay on the real clock.
async function hover(element: HTMLElement) {
  const view = dom!.window;
  await act(async () => {
    for (const type of ["pointerover", "pointerenter", "pointermove"])
      element.dispatchEvent(new view.PointerEvent(type, { bubbles: true, pointerType: "mouse" }));
    for (const type of ["mouseover", "mouseenter", "mousemove"])
      element.dispatchEvent(new view.MouseEvent(type, { bubbles: true }));
    // timeout: a test's wait for the tooltip; past it the test's own assertion fails.
    const deadline = Date.now() + 5000;
    while (!document.querySelector('[role="tooltip"]') && Date.now() < deadline)
      await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

const CSS = readFileSync(new URL("./machineChip.css", import.meta.url), "utf8");
/// The declarations of every rule whose selector list names `selector` alone, joined.
function rule(selector: string): string {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const found = [...CSS.matchAll(new RegExp(`(?:^|[},])\\s*${escaped}\\s*(?:,[^{]*)?\\{([^}]*)\\}`, "gm"))];
  if (found.length === 0) throw new Error(`no rule for ${selector}`);
  return found.map((match) => match[1]).join("\n");
}

const LONG_REASON =
  "Restore failed at download: the machine stopped answering after 48 of 212 files and the copy was rolled back";

test("a failed move's whole reason wraps in the menu, never cut mid-word, and goes with the next good move", async () => {
  const failed: PlaceState = {
    ...LOCAL,
    move: { ...MOVE, state: "failed", canCancel: false, canRetry: true, reason: LONG_REASON },
  };
  await draw({ machine: { kind: "local", name: "Studio" }, place: failed, offloads: ["move"] });
  await open();
  const line = document.querySelector<HTMLElement>(".acpmux-machine-menu-failed")!;
  expect(line.textContent).toBe(`Last attempt failed: ${LONG_REASON}`);
  // Wrapped: Leo saw "Last attempt failed: Couldn't move the ch…" (2026-12-03), which told him nothing.
  const css = rule(".acpmux-machine-menu-failed");
  expect(css).toContain("white-space: normal");
  expect(css).not.toContain("text-overflow: ellipsis");
  expect(row("machine-retry-move")).not.toBeNull();
  // The move went through on the next try: the line is gone, and the chip says nothing of a failure.
  await draw({
    machine: { kind: "local", name: "Studio" },
    place: { mode: "cloud", at: "cloud", cloudName: "atlas-box", move: { ...MOVE, state: "live" } },
    offloads: ["bringBack"],
  });
  expect(document.querySelector(".acpmux-machine-menu-failed")).toBeNull();
  expect(dot()).toBeNull();
  expect(chip().querySelector(".acpmux-machine-chip-icon > svg")).not.toBeNull();
});

test("a move Cloud refused for the chat's agent says Not moved and why, with no Retry and no raw refusal", async () => {
  const reason =
    'Couldn\'t move the chat. acpmux refused the request: transfer.harness: agent "claude-sr2" is not configured here';
  const failed: PlaceState = {
    ...LOCAL,
    move: {
      ...MOVE,
      from: "Studio",
      to: "Cloud Machine 5",
      state: "failed",
      step: "carry",
      stepIndex: 4,
      chipState: "notMoved",
      canCancel: false,
      canRetry: false,
      reason,
      failure: { cause: "agentNotOnTarget", code: "transfer.harness", agent: "claude-sr2" },
    },
  };
  await draw({ machine: { kind: "local", name: "Studio" }, place: failed, offloads: ["move"] });
  expect(text(".acpmux-machine-chip-state")).toBe("Not moved");
  expect(dot()).toBe("error");
  await open();
  const line = document.querySelector<HTMLElement>(".acpmux-machine-menu-failed")!;
  expect(line.textContent).toContain("Not moved: Cloud Machine 5 can't run this chat's agent");
  expect(line.textContent).toContain("claude-sr2");
  expect(line.textContent).not.toContain("transfer.harness");
  expect(line.textContent).not.toContain("acpmux refused");
  expect(row("machine-retry-move")).toBeNull();
});

test("a failed move with no reason still says it failed", async () => {
  const failed: PlaceState = { ...LOCAL, move: { ...MOVE, state: "failed", canCancel: false, canRetry: true } };
  await draw({ machine: { kind: "local", name: "Studio" }, place: failed, offloads: ["move"] });
  await open();
  expect(document.querySelector(".acpmux-machine-menu-failed")!.textContent).toBe("Last attempt failed");
  // Retry stands in for Move to Cloud: never two rows that start the same move.
  expect(row("machine-retry-move")).not.toBeNull();
  expect(row("machine-move-cloud")).toBeNull();
});

const CLOUD: PlaceState = { mode: "cloud", at: "cloud", cloudName: "atlas-box" };
const ATLAS = { kind: "cloud", name: "atlas-box" } as const;
const machine = (stage: string, name = "atlas-box") =>
  setCloudMachinesForTest([{ id: "vm-1", name, stage, size: { cpu: 4, memoryMb: 16384, diskMb: 65536 } }]);
const text = (selector: string) => document.querySelector(selector)?.textContent;
const rows = () => [...document.querySelectorAll<HTMLElement>('[role="menuitem"]')];

/// Opens the Move to a device submenu from the keyboard, as a person without a pointer does.
async function openDevices() {
  await open();
  const trigger = rows().find((item) => item.textContent?.includes("Move to a device"))!;
  await act(async () => {
    trigger.focus();
    trigger.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }));
  });
  await settle();
  await settle();
}

test("a raw id is never the machine's name: the chip says Cloud and its size", async () => {
  const raw = "chat-9e1847ba4db343bc";
  machine("ready", raw);
  const targets: HeaderMoveTarget[] = [{ id: "vm-2", label: "chat-0f3a9c1d77e24b6a", kind: "cloud" }];
  await draw({
    machine: { kind: "cloud", name: raw },
    place: { ...CLOUD, cloudName: raw },
    offloads: ["bringBack"],
    targets,
  });
  // The name is the shared one (useMachineName): Cloud and the record's size.
  expect(text(".acpmux-machine-chip-name")).toBe("Cloud · 4 vCPU");
  expect(chip().getAttribute("aria-label")).toBe("Machine: Cloud · 4 vCPU");
  await openDevices();
  // The record is still found by the id the app gave: its size and state draw under the friendly name.
  expect(text(".acpmux-machine-card-name")).toBe("Cloud · 4 vCPU");
  expect(text(".acpmux-machine-card-specs")).toContain("4 vCPU");
  expect(text(".acpmux-machine-card-status")).toBe("Awake");
  expect(row("machine-move-vm-2")!.textContent).toBe("Cloud");
  expect(document.body.textContent).not.toContain("9e1847ba");
  expect(document.body.textContent).not.toContain("0f3a9c1d");
});

test("a very long name is one cut line in the chip and the menu, whole on hover", async () => {
  const long = "atlas-box-for-the-whole-platform-team-shared-staging-and-release-builds-2026";
  await draw({ machine: { kind: "local", name: long }, place: LOCAL, offloads: ["move"] });
  expect(text(".acpmux-machine-chip-name")).toBe(long);
  // The chip's own tooltip and its VoiceOver name carry the whole name.
  expect(chip().getAttribute("title")).toBe(`Machine: ${long}`);
  for (const selector of [".acpmux-machine-chip-name", ".acpmux-machine-menu-name", ".acpmux-machine-menu-row-name"]) {
    const css = rule(selector);
    expect(css).toContain("text-overflow: ellipsis");
    expect(css).toContain("white-space: nowrap");
  }
  // Only the name gives way: the icon, the state word and the chevron keep their size.
  expect(rule(".acpmux-machine-chip > :is(.acpmux-machine-chip-state, svg)")).toContain("flex: none");
  await open();
  await hover(document.querySelector<HTMLElement>(".acpmux-machine-menu-name")!);
  expect(text('[role="tooltip"]')).toBe(long);
});

test("zero, one and many devices: a line that says there is none, this Mac alone, then every machine", async () => {
  machine("ready");
  await draw({ machine: ATLAS, place: CLOUD });
  await open();
  expect(text(".acpmux-machine-menu-note")).toBe("No other device to move to");
  expect(rows()).toEqual([]);
  // One device: this Mac.
  await draw({ machine: ATLAS, place: CLOUD, offloads: ["bringBack"], localName: "Studio" });
  expect(document.querySelector(".acpmux-machine-menu-note")).toBeNull();
  await act(async () => chip().click());
  await settle();
  await openDevices();
  expect(row("machine-move-local")!.querySelector(".acpmux-machine-menu-row-name")?.textContent).toBe("Move to Local");
  expect(row("machine-move-local")!.textContent).toContain("Studio");
  await act(async () => chip().click());
  await settle();
  // Thirty machines: each is a row of the one scrolling submenu, this Mac first.
  const many: HeaderMoveTarget[] = Array.from({ length: 30 }, (_, index) => ({
    id: `vm-${index + 2}`,
    label: `box-${index + 1}`,
    kind: "cloud",
  }));
  await draw({ machine: ATLAS, place: CLOUD, offloads: ["bringBack"], localName: "Studio", targets: many });
  await openDevices();
  const devices = [...document.querySelectorAll<HTMLElement>('[data-value^="machine-move-"]')];
  expect(devices.map((item) => item.querySelector(".acpmux-machine-menu-row-name")?.textContent)).toEqual([
    "Move to Local",
    ...many.map((target) => target.label),
  ]);
});

test("a move the app would refuse is greyed with why, and a click on it starts nothing", async () => {
  const { calls, actions } = recorder();
  // Signed out, on this Mac.
  await draw(
    {
      machine: { kind: "local", name: "Studio" },
      place: LOCAL,
      offloads: ["move"],
      offloadReasons: { move: "Sign in to cmux to move this chat to Cloud" },
    },
    actions,
  );
  await open();
  const toCloud = row("machine-move-cloud")!;
  expect(toCloud.getAttribute("aria-disabled")).toBe("true");
  expect(toCloud.querySelector(".ui-menu-subtitle")!.textContent).toBe("Sign in to cmux to move this chat to Cloud");
  await act(async () => toCloud.click());
  expect(calls.move).toEqual([]);
  await act(async () => chip().click());
  await settle();
  // On Cloud: a chat with no folder to copy home, and machines that are offline or going away.
  machine("ready");
  await draw(
    {
      machine: ATLAS,
      place: CLOUD,
      offloads: ["bringBack"],
      offloadReasons: { bringBack: "This chat has no folder on the machine to copy." },
      targets: [
        { id: "vm-2", label: "gpu-box", kind: "cloud", status: "Awake" },
        { id: "vm-3", label: "build-box", kind: "cloud", reason: "Offline: last seen 3 hours ago" },
      ],
    },
    actions,
  );
  await openDevices();
  const home = row("machine-move-local")!;
  expect(home.getAttribute("aria-disabled")).toBe("true");
  expect(home.querySelector(".ui-menu-subtitle")!.textContent).toBe("This chat has no folder on the machine to copy.");
  const offline = row("machine-move-vm-3")!;
  expect(offline.getAttribute("aria-disabled")).toBe("true");
  expect(offline.querySelector(".ui-menu-subtitle")!.textContent).toBe("Offline: last seen 3 hours ago");
  await act(async () => {
    home.click();
    offline.click();
  });
  expect(calls).toEqual({ move: [], moveTo: [], cancel: 0, retry: 0 });
  // A machine that would take the chat says its state and moves it on one click.
  const awake = row("machine-move-vm-2")!;
  expect(awake.getAttribute("aria-disabled")).not.toBe("true");
  expect(awake.querySelector(".ui-menu-subtitle")!.textContent).toBe("Awake");
  await act(async () => awake.click());
  await settle();
  expect(calls.moveTo).toEqual(["vm-2"]);
});

test("the chip says what its card says of a machine that is asleep, waking, failed or being deleted", async () => {
  const seen: Record<string, [string | null, string | undefined, string | null]> = {};
  for (const stage of ["ready", "paused", "booting", "failed", "deleting"]) {
    machine(stage);
    await draw({ machine: ATLAS, place: CLOUD });
    seen[stage] = [dot(), text(".acpmux-machine-chip-state"), chip().getAttribute("aria-label")];
  }
  expect(seen).toEqual({
    ready: [null, undefined, "Machine: atlas-box"],
    paused: ["idle", "Asleep", "Machine: atlas-box, Asleep"],
    booting: ["busy", "Waking", "Machine: atlas-box, Waking"],
    failed: ["error", "Failed", "Machine: atlas-box, Failed"],
    deleting: ["idle", undefined, "Machine: atlas-box"],
  });
  // Asleep: the card under the chip offers Wake machine.
  machine("paused");
  await draw({ machine: ATLAS, place: CLOUD });
  await open();
  expect(text(".acpmux-machine-card-status")).toBe("Asleep");
  expect(row("machine-wake")).not.toBeNull();
});

test("Wake machine keeps the menu open, so the person sees Asleep turn to Waking", async () => {
  const sent: string[] = [];
  setNativeHost((method) => {
    sent.push(method);
    return new Promise(() => {});
  });
  try {
    machine("paused");
    await draw({ machine: ATLAS, place: CLOUD });
    expect(text(".acpmux-machine-chip-state")).toBe("Asleep");
    await open();
    expect(text(".acpmux-machine-card-status")).toBe("Asleep");
    await act(async () => row("machine-wake")!.click());
    await settle();
    expect(sent).toContain("cloudMachine.resume");
    expect(text(".acpmux-machine-card-status")).toBe("Waking");
    expect(text(".acpmux-machine-chip-state")).toBe("Waking");
  } finally {
    setNativeHost(undefined);
  }
});

test("a move in flight offers Cancel alone, on every reopen, and one click is one call", async () => {
  const { calls, actions } = recorder();
  const moving: PlaceState = { ...LOCAL, move: MOVE };
  await draw({ machine: { kind: "local", name: "Studio" }, place: moving, offloads: ["move"] }, actions);
  expect(text(".acpmux-machine-chip-state")).toBe("Setting up");
  for (let pass = 0; pass < 2; pass += 1) {
    await open();
    expect(rows().map((item) => item.getAttribute("data-value"))).toEqual(["machine-cancel-move"]);
    await act(async () => chip().click());
    await settle();
  }
  // A double click on Cancel: the menu closes on the first, so the second finds no row.
  await open();
  const cancel = row("machine-cancel-move")!;
  await act(async () => cancel.click());
  await settle();
  await settle();
  expect(row("machine-cancel-move")).toBeNull();
  expect(calls.cancel).toBe(1);
  // Cancelled, then failed: Retry once, and Move to Cloud is not offered beside it.
  await draw(
    {
      machine: { kind: "local", name: "Studio" },
      place: { ...LOCAL, move: { ...MOVE, state: "failed", canCancel: false, canRetry: true } },
      offloads: ["move"],
    },
    actions,
  );
  await open();
  expect(rows().map((item) => item.getAttribute("data-value"))).toEqual(["machine-retry-move"]);
  await act(async () => row("machine-retry-move")!.click());
  await settle();
  await settle();
  expect(row("machine-retry-move")).toBeNull();
  expect(calls).toEqual({ move: [], moveTo: [], cancel: 1, retry: 1 });
  // Past the point a move can be cancelled there is no row, and no separator over nothing.
  await draw(
    {
      machine: { kind: "local", name: "Studio" },
      place: { ...LOCAL, move: { ...MOVE, step: "attach", stepIndex: 6, canCancel: false, finishing: true } },
    },
    actions,
  );
  await open();
  expect(rows()).toEqual([]);
  expect(document.querySelector('.acpmux-machine-menu [role="separator"]')).toBeNull();
});

test("Cancel on a move to a Cloud machine known only by its id says Cloud, not this Mac", async () => {
  const { actions } = recorder();
  const moving: PlaceState = { ...LOCAL, move: { ...MOVE, to: "chat-9e1847ba4db343bc" } };
  await draw({ machine: { kind: "local", name: "Studio" }, place: moving, offloads: ["move"] }, actions);
  await open();
  const cancel = row("machine-cancel-move")!;
  expect(cancel.textContent).toBe(translate("machineChip.cancelMove", { to: translate("place.cloud") }));
  expect(cancel.textContent).not.toContain("Studio");
  expect(cancel.textContent).not.toContain("chat-9e18");
});

test("the chip opens from the keyboard and names its machine and state for VoiceOver", async () => {
  await draw({ machine: { kind: "local", name: "Studio" }, place: { ...LOCAL, move: MOVE }, offloads: ["move"] });
  const button = chip();
  expect(button.tagName).toBe("BUTTON");
  expect(button.getAttribute("aria-haspopup")).toBe("menu");
  expect(button.getAttribute("aria-label")).toBe("Machine: Studio, Setting up");
  // The dot is decoration: its meaning is the word in the label.
  expect(button.querySelector(".acpmux-machine-chip-dot")!.getAttribute("aria-hidden")).toBe("true");
  await act(async () => {
    button.focus();
    button.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    button.click();
  });
  await settle();
  await settle();
  expect(button.getAttribute("aria-expanded")).toBe("true");
  expect(document.querySelector('[role="menu"]')!.getAttribute("aria-label")).toBe("Machine: Studio, Setting up");
});

test("the chip is a control of the row: nothing draws on it, a narrow composer drops its word then its name", () => {
  // In the row's flow after the mode chip, the free space either side of it: never `position: absolute`
  // over the mode, the context ring and the model picker, as it was in a pane under about 560 px.
  const slot = rule('.acpmux-machine-chip-slot[data-place="center"]');
  expect(slot).not.toMatch(/position:\s*absolute/);
  expect(slot).not.toMatch(/\bleft:\s*50%/);
  expect(slot).toContain("order: -2");
  expect(slot).toMatch(/margin-inline: var\(--ds-space-1\) auto/);
  // It gives way down to a floor, never to nothing (it was squeezed to 4 px in a 360 px pane).
  expect(slot).toContain("min-width: var(--acpmux-machine-chip-floor)");
  // The composer's own width decides what the chip shows, before the row's fit shortens a label.
  expect(CSS).toMatch(
    /@container composer \(max-width: 620px\) \{[^@]*\.acpmux-machine-chip-state \{\s*display: none;/,
  );
  expect(CSS).toMatch(/@container composer \(max-width: 520px\) \{[^@]*\.acpmux-machine-chip-name \{\s*display: none;/);
  // Logical sides only: the state word's separator gap is at its inline end and the dot sits inline instead of hanging off the icon.
  expect(rule(".acpmux-machine-chip-state::before")).toContain("margin-inline-end:");
  expect(CSS).not.toContain(".acpmux-machine-chip-icon > .acpmux-machine-chip-dot");
  expect(CSS).not.toMatch(/\b(?:margin|padding)-(?:left|right)\b/);
  expect(CSS).not.toMatch(/^\s*right:\s*-/m);
  // The Customize button (an experiment) shared the row's center: beside the chip it hangs off the chip's end.
  expect(rule('.acpmux-machine-chip-slot[data-place="center"] > .acpmux-composer-customize')).toContain(
    "inset-inline-start: 100%",
  );
});

// Leo, 2026-12-04: "just get rid of the pickers in the composer and put the good refined one in session info".
test("Session Info's chooser: one list, Cloud is the move, no name head, no second Move to Cloud", async () => {
  const picked: string[] = [];
  await draw({
    machine: { kind: "local", name: "Studio" },
    place: LOCAL,
    offloads: ["move"],
    trigger: "row",
    choices: { modes: ["local", "cloud"], pin: "local", setPin: (pin) => void picked.push(pin) },
  });
  await open();
  expect(row("machine-move-cloud")).toBeNull();
  expect(document.querySelector(".acpmux-machine-menu-head")).toBeNull();
  expect(choice(translate("place.local"))?.getAttribute("aria-checked")).toBe("true");
  expect(choice(translate("place.cloud"))?.textContent).toContain(translate("hybrid.pin.cloud.hint"));
  await act(async () => choice(translate("place.cloud"))!.click());
  await settle();
  expect(picked).toEqual(["cloud"]);
});

test("Session Info's chooser while a move runs: Cancel above the list, the other choice greyed", async () => {
  await draw({
    machine: { kind: "local", name: "Studio" },
    place: { ...LOCAL, move: MOVE },
    offloads: ["move"],
    trigger: "row",
    choices: { modes: ["local", "cloud"], pin: "local", setPin: () => undefined },
  });
  await open();
  expect(row("machine-cancel-move")).not.toBeNull();
  expect(choice(translate("place.cloud"))?.getAttribute("aria-disabled")).toBe("true");
});

test("Session Info's chooser: a move the app would refuse greys its choice with why", async () => {
  await draw({
    machine: { kind: "local", name: "Studio" },
    place: LOCAL,
    offloads: ["move"],
    offloadReasons: { move: "Sign in to cmux to move this chat to Cloud" },
    trigger: "row",
    choices: { modes: ["local", "cloud"], pin: "local", setPin: () => undefined },
  });
  await open();
  const cloud = choice(translate("place.cloud"))!;
  expect(cloud.getAttribute("aria-disabled")).toBe("true");
  expect(cloud.querySelector(".ui-menu-subtitle")!.textContent).toBe("Sign in to cmux to move this chat to Cloud");
});
