// The machine chip's menu as a person meets it (MachineChip.tsx), drawn in a DOM: what each state of
// the chat's place puts in the menu, and what the rows say. The words' model is machineChipModel.test.ts.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
import type { MoveView, PlaceState } from "../place/placeModel";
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
const dot = () => chip().querySelector(".acpmux-machine-chip-dot")!.getAttribute("data-dot");
const row = (value: string) => document.querySelector<HTMLElement>(`[data-value="${value}"]`);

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
    const deadline = Date.now() + 5000;
    while (!document.querySelector('[role="tooltip"]') && Date.now() < deadline)
      await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

const CSS = readFileSync(new URL("./machineChip.css", import.meta.url), "utf8");
/// The declarations of the first rule whose selector list names `selector` alone.
function rule(selector: string): string {
  const escaped = selector.replace(/[.[\]"=-]/g, "\\$&");
  const found = new RegExp(`(?:^|[},])\\s*${escaped}\\s*(?:,[^{]*)?\\{([^}]*)\\}`, "m").exec(CSS);
  if (!found) throw new Error(`no rule for ${selector}`);
  return found[1]!;
}

const LONG_REASON =
  "Restore failed at download: the machine stopped answering after 48 of 212 files and the copy was rolled back";

test("a failed move's reason is one cut line with the whole reason on hover, and goes with the next good move", async () => {
  const failed: PlaceState = {
    ...LOCAL,
    move: { ...MOVE, state: "failed", canCancel: false, canRetry: true, reason: LONG_REASON },
  };
  await draw({ machine: { kind: "local", name: "Studio" }, place: failed, offloads: ["move"] });
  await open();
  const line = document.querySelector<HTMLElement>(".acpmux-machine-menu-failed")!;
  expect(line.textContent).toBe(`Last attempt failed: ${LONG_REASON}`);
  // The whole reason on hover: the kit's tooltip (no native title), opened by the pointer.
  expect(line.hasAttribute("title")).toBe(false);
  await hover(line);
  expect(document.querySelector('[role="tooltip"]')?.textContent).toBe(`Last attempt failed: ${LONG_REASON}`);
  // One line: the stylesheet cuts it with an ellipsis instead of wrapping the menu taller.
  const css = rule(".acpmux-machine-menu-failed");
  expect(css).toContain("white-space: nowrap");
  expect(css).toContain("text-overflow: ellipsis");
  expect(css).toContain("overflow: hidden");
  // The move went through on the next try: the line is gone, and the chip says nothing of a failure.
  await draw({
    machine: { kind: "local", name: "Studio" },
    place: { mode: "cloud", at: "cloud", cloudName: "atlas-box", move: { ...MOVE, state: "live" } },
    offloads: ["bringBack"],
  });
  expect(document.querySelector(".acpmux-machine-menu-failed")).toBeNull();
  expect(dot()).toBe("live");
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
