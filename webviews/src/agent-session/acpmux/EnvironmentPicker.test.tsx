// The environment picker's Cloud row (Labs, cloudRun.ts): picking it makes Cloud where the new
// chat runs and hands the keyboard back to the prompt, on the first pick as on a repeat, so Return
// sends the draft. A machine picked after it makes the chat a chat here again.
import { afterEach, expect, test } from "bun:test";
import { act, useState, type ComponentProps } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { EnvironmentPicker } from "./EnvironmentPicker";
import type { RunMode } from "./sandboxRun";
import { translate } from "./i18n";
import { setCloudPlanForTest } from "./cloudMachines";
import { settleReact } from "../../../test/support/domTeardown";
import { openPicker } from "./pickerOpeners";
import { readFileSync } from "node:fs";
import { join } from "node:path";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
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
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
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

/// A new chat's composer: its prompt, and the picker with Run as rows the test can read back.
function Composer({
  modes,
  picks,
  start,
  signedIn = true,
  connects = [],
}: {
  modes: RunMode[];
  picks: string[];
  start: RunMode;
  signedIn?: boolean;
  connects?: string[];
}) {
  const [mode, setMode] = useState<RunMode>(start);
  return (
    <div className="nt-composer">
      <textarea aria-label="prompt" />
      <EnvironmentPicker
        label="Environment"
        menu="Computer"
        value="This Mac"
        face={<span>{mode === "cloud" ? "Cloud" : "This Mac"}</span>}
        environments={[
          { id: "local", label: "This Mac", kind: "local", connected: true },
          { id: "gpu-box", label: "gpu-box", kind: "ssh", connected: true },
        ]}
        current="local"
        onPick={(id) => picks.push(id)}
        onConnect={(kind) => connects.push(kind)}
        cloudSignedIn={signedIn}
        runMode={{
          mode,
          onMode: (next) => {
            modes.push(next);
            setMode(next);
          },
        }}
      />
    </div>
  );
}

async function render(start: RunMode, signedIn?: boolean) {
  const container = installDom();
  const modes: RunMode[] = [];
  const picks: string[] = [];
  const connects: string[] = [];
  await act(async () => {
    root = createRoot(container);
    root.render(
      <Composer
        modes={modes}
        picks={picks}
        start={start}
        connects={connects}
        {...(signedIn === undefined ? {} : { signedIn })}
      />,
    );
  });
  return { container, modes, picks, connects };
}

/// The links a pick opened (`<a>.click()`), while `body` runs.
async function linksOpened(body: () => Promise<void>): Promise<string[]> {
  const clicked: string[] = [];
  const original = dom!.window.HTMLAnchorElement.prototype.click;
  dom!.window.HTMLAnchorElement.prototype.click = function click(this: HTMLAnchorElement) {
    clicked.push(this.href);
  };
  try {
    await body();
  } finally {
    dom!.window.HTMLAnchorElement.prototype.click = original;
  }
  return clicked;
}

async function open(container: HTMLElement) {
  await act(async () => container.querySelector<HTMLButtonElement>(".acpmux-location-button")!.click());
  await settle();
}

/// The machine list: Machines… on the control's right-click menu (the main list is This Mac and Cloud).
async function openMachines(container: HTMLElement) {
  const button = container.querySelector<HTMLButtonElement>(".acpmux-location-button")!;
  await act(async () =>
    button.dispatchEvent(
      new dom!.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 10, clientY: 10 }),
    ),
  );
  const item = [...document.querySelectorAll<HTMLElement>('[role="menu"] [role="menuitem"]')].find(
    (candidate) => candidate.textContent === translate("composer.machinesList"),
  );
  expect(item).toBeTruthy();
  await act(async () => item!.click());
  await settle();
}

async function choose(selector: string) {
  const row = document.querySelector<HTMLElement>(`.acpmux-env-popover ${selector}`);
  expect(row).not.toBeNull();
  const option = row!.closest<HTMLElement>('[role="option"]') ?? row!;
  await act(async () => option.click());
  await settle();
}

test("the Cloud row heads the Cloud section and picking it makes Cloud the mode and focuses the prompt", async () => {
  const { container, modes } = await render("persistent");
  await open(container);
  await choose('[data-mode="cloud"]');
  expect(modes).toEqual(["cloud"]);
  // The first pick too: the popover returns no focus, so Return would not reach the prompt.
  expect(document.activeElement).toBe(container.querySelector("textarea"));
  expect(container.querySelector(".acpmux-location-button")?.textContent).toBe("Cloud");
});

test("with no Cloud plan the Cloud row stays one line with a lock Upgrade pill", async () => {
  setCloudPlanForTest({ state: "none", id: null, maxSize: null });
  try {
    const { container, modes } = await render("persistent");
    await open(container);
    const row = document.querySelector<HTMLElement>('.acpmux-env-popover [data-mode="cloud"]')!;
    expect(row.hasAttribute("data-plan-locked")).toBe(true);
    const pill = row.querySelector<HTMLElement>(".acpmux-location-lock-pill[data-plan-lock='next_plus']");
    expect(pill).not.toBeNull();
    expect(pill!.querySelector("svg")).not.toBeNull();
    expect(pill!.textContent).toBe(translate("computer.action.upgrade"));
    expect(pill!.getAttribute("aria-label")).toBe(translate("cloudOptions.planNeeded", { plan: "cmux NEXT Plus" }));
    // Single-line row: no second-line description text under Cloud, and no empty trailing check slot.
    expect(row.querySelector(".acpmux-menu-description")).toBeNull();
    expect(row.querySelector(".acpmux-location-check")).toBeNull();
    // Not a pick: with no plan, Cloud opens Settings > Cloud's plans and stays unchosen (cloudGate.ts).
    const links = await linksOpened(() => choose('[data-mode="cloud"]'));
    expect(modes).toEqual([]);
    expect(links).toEqual(["cmux://settings/cloud"]);
  } finally {
    act(() => setCloudPlanForTest());
  }
});

test("signed out, the Cloud row stays one line with a lock Sign in pill and picking it signs in first", async () => {
  setCloudPlanForTest({ state: "none", id: null, maxSize: null });
  try {
    const { container, modes, connects } = await render("persistent", false);
    await open(container);
    const row = document.querySelector<HTMLElement>('.acpmux-env-popover [data-mode="cloud"]')!;
    expect(row.hasAttribute("data-sign-in-locked")).toBe(true);
    expect(row.hasAttribute("data-plan-locked")).toBe(false);
    const pill = row.querySelector<HTMLElement>(".acpmux-location-lock-pill[data-sign-in-lock]");
    expect(pill).not.toBeNull();
    expect(pill!.querySelector("svg")).not.toBeNull();
    expect(pill!.textContent).toBe(translate("source.github.signIn"));
    expect(pill!.getAttribute("aria-label")).toBe(translate("composer.cloudSignIn"));
    expect(row.querySelector(".acpmux-menu-description")).toBeNull();
    expect(row.querySelector(".acpmux-location-check")).toBeNull();
    await choose('[data-mode="cloud"]');
    expect(modes).toEqual([]);
    expect(connects).toEqual(["cloudSignIn"]);
  } finally {
    act(() => setCloudPlanForTest());
  }
});

test("before the app answers whether the person is signed in, a Cloud pick signs in rather than guessing", async () => {
  setCloudPlanForTest({ state: "none", id: null, maxSize: null });
  try {
    const container = installDom();
    const modes: RunMode[] = [];
    const connects: string[] = [];
    function Unknown() {
      const [mode, setMode] = useState<RunMode>("persistent");
      return (
        <div className="nt-composer">
          <textarea aria-label="prompt" />
          <EnvironmentPicker
            label="Environment"
            menu="Computer"
            value="This Mac"
            face={<span>This Mac</span>}
            environments={[{ id: "local", label: "This Mac", kind: "local", connected: true }]}
            current="local"
            onPick={() => undefined}
            onConnect={(kind) => connects.push(kind)}
            runMode={{
              mode,
              onMode: (next) => {
                modes.push(next);
                setMode(next);
              },
            }}
          />
        </div>
      );
    }
    await act(async () => {
      root = createRoot(container);
      root.render(<Unknown />);
    });
    await open(container);
    // Nothing says the person is signed out yet, so the row reads Cloud with neither Sign in nor Upgrade pill (cmux#75337).
    const row = document.querySelector<HTMLElement>('.acpmux-env-popover [data-mode="cloud"]')!;
    expect(row.querySelector("[data-sign-in-lock]")).toBeNull();
    expect(row.querySelector("[data-plan-lock]")).toBeNull();
    expect(row.querySelector(".acpmux-menu-description")).toBeNull();
    await choose('[data-mode="cloud"]');
    expect(modes).toEqual([]);
    expect(connects).toEqual(["cloudSignIn"]);
  } finally {
    act(() => setCloudPlanForTest());
  }
});

test("when Cloud is already checked while locked, the check icon stays beside the lock pill", async () => {
  setCloudPlanForTest({ state: "none", id: null, maxSize: null });
  try {
    const { container } = await render("cloud");
    await open(container);
    const row = document.querySelector<HTMLElement>('.acpmux-env-popover [data-mode="cloud"]')!;
    expect(row.querySelector(".acpmux-location-lock-pill[data-plan-lock='next_plus']")).not.toBeNull();
    expect(row.querySelector(".acpmux-location-check svg")).not.toBeNull();
  } finally {
    act(() => setCloudPlanForTest());
  }
});

test("signed in, the Cloud row never shows a Sign in pill", async () => {
  const { container } = await render("persistent", true);
  await open(container);
  const row = document.querySelector<HTMLElement>('.acpmux-env-popover [data-mode="cloud"]')!;
  expect(row.querySelector("[data-sign-in-lock]")).toBeNull();
});

test("an unread plan never locks the Cloud row", async () => {
  const { container } = await render("persistent");
  await open(container);
  expect(document.querySelector('.acpmux-env-popover [data-mode="cloud"]')).not.toBeNull();
  expect(document.querySelector('.acpmux-env-popover [data-mode="cloud"][data-plan-locked]')).toBeNull();
});

test("picking Cloud again changes nothing and still focuses the prompt", async () => {
  const { container, modes } = await render("cloud");
  await open(container);
  expect(document.querySelector('.acpmux-env-popover [data-mode="cloud"][data-current]')).not.toBeNull();
  await choose('[data-mode="cloud"]');
  expect(modes).toEqual([]);
  expect(document.activeElement).toBe(container.querySelector("textarea"));
});

test("a machine picked while Cloud is the mode makes the chat a chat here again", async () => {
  const { container, modes, picks } = await render("cloud");
  await openMachines(container);
  await choose('[data-kind="ssh"]');
  expect(modes).toEqual(["persistent"]);
  expect(picks).toEqual(["gpu-box"]);
});

// Other devices (Austin, 2026-11-12): a new chat's combined list has This Mac, Cloud and Other
// devices, whose count is the person's machines a chat can start on now; it opens those machines in
// place (no Cloud machine), each saying how it connects, then Add Machine….
const DEVICES = [
  { id: "local", label: "This Mac", kind: "local" as const, connected: true },
  { id: "studio", label: "studio", kind: "ssh" as const, connected: true },
  { id: "laptop", label: "laptop", kind: "ssh" as const, state: "connecting" },
  { id: "gpu-box", label: "gpu-box", kind: "ssh" as const, connected: true },
  { id: "vm-1", label: "vm-1", kind: "cloud" as const, connected: true },
];

async function renderDevices(
  environments: ComponentProps<typeof EnvironmentPicker>["environments"],
  props: Partial<ComponentProps<typeof EnvironmentPicker>> = {},
) {
  const container = installDom();
  const picks: string[] = [];
  const connects: string[] = [];
  await act(async () => {
    root = createRoot(container);
    root.render(
      <div className="nt-composer">
        <textarea aria-label="prompt" />
        <EnvironmentPicker
          label="Environment"
          menu="Computer"
          value="This Mac"
          face={<span>This Mac</span>}
          environments={environments}
          current="local"
          onPick={(id) => picks.push(id)}
          onConnect={(kind) => connects.push(kind)}
          otherDevices
          cloudSignedIn
          {...props}
        />
      </div>,
    );
  });
  return { container, picks, connects };
}

const optionRows = () =>
  [...document.querySelectorAll<HTMLElement>('.acpmux-env-popover [role="option"]')].filter(
    (option) => option.querySelector(".acpmux-env-row") !== null,
  );
const rowLabel = (option: HTMLElement) => option.querySelector(".acpmux-menu-label")?.textContent ?? "";
/// Other devices' rows, in its list open to the side of the main one.
const sideOptions = () =>
  [
    ...document.querySelectorAll<HTMLElement>(
      '.acpmux-env-side.acpmux-env-devices:not(.acpmux-env-agents) [role="option"]',
    ),
  ].filter((option) => option.querySelector(".acpmux-env-row") !== null);
const mainOptions = () =>
  [...document.querySelectorAll<HTMLElement>('.acpmux-env-popover:not(.acpmux-env-side) [role="option"]')].filter(
    (option) => option.querySelector(".acpmux-env-row") !== null,
  );
async function key(target: Element, name: string) {
  await act(async () =>
    target.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: name, bubbles: true, cancelable: true })),
  );
  await settle();
}

// A new chat's list: Cloud is where it may run (`runMode`).
const NEW_CHAT = { runMode: { mode: "persistent" as RunMode, onMode: () => undefined } };

test("Other devices follows Cloud with the count of the person's machines a chat can start on", async () => {
  const { container } = await renderDevices(DEVICES, NEW_CHAT);
  await open(container);
  expect(optionRows().map(rowLabel)).toEqual([
    translate("composer.thisMac"),
    translate("composer.cloud"),
    translate("composer.otherDevices"),
  ]);
  const row = document.querySelector('.acpmux-env-popover [data-action="otherDevices"]')!;
  // studio and gpu-box are ready and laptop is still dialing (a pick too); vm-1 is a Cloud machine.
  expect(row.querySelector(".acpmux-env-count")?.textContent).toBe("3");
  expect(row.querySelector(".acpmux-env-more-chevron")).not.toBeNull();
});

test("Other devices with no machine still shows, with no count, and opens Add Machine…", async () => {
  const { container, connects } = await renderDevices([DEVICES[0]!, DEVICES[4]!]);
  await open(container);
  const row = document.querySelector('.acpmux-env-popover [data-action="otherDevices"]')!;
  // Its count's slot stays, empty, so a count landing never widens the list.
  expect(row.querySelector(".acpmux-env-count")?.textContent).toBe("");
  await choose('[data-action="otherDevices"]');
  expect(sideOptions().map(rowLabel)).toEqual([translate("composer.addMachine")]);
  await choose('[data-action="addMachine"]');
  expect(connects).toEqual(["addMachine"]);
});

test("Other devices opens the person's own machines, ready first, with how each connects and no Cloud machine", async () => {
  const { container, picks } = await renderDevices(DEVICES);
  await open(container);
  await choose('[data-action="otherDevices"]');
  expect(sideOptions().map(rowLabel)).toEqual(["gpu-box", "studio", "laptop", translate("composer.addMachine")]);
  const ready = sideOptions()[0]!;
  expect(ready.querySelector(".acpmux-menu-description")?.textContent).toBe(translate("composer.envSSH"));
  expect(ready.querySelector('.acpmux-env-status[data-connected="true"]')).not.toBeNull();
  // A machine still connecting is never greyed and says no state (Leo, 2026-11-24: "all the
  // connecting... indicators and the graying out of workspaces, nah let's not do that"): it is a pick,
  // and the chat starts once its link is up.
  const laptop = sideOptions()[2]!;
  expect(laptop.querySelector('[data-ready="false"]')).toBeNull();
  expect(laptop.textContent).not.toContain(translate("machineLink.connecting"));
  await act(async () => laptop.click());
  await settle();
  expect(picks).toEqual(["laptop"]);
  expect(document.querySelector(".acpmux-env-popover")).toBeNull();
});

test("a device picked stays checked in the main list", async () => {
  const picked = await renderDevices(DEVICES, { current: "studio", ...NEW_CHAT });
  await open(picked.container);
  expect(optionRows().map(rowLabel)).toEqual([
    translate("composer.thisMac"),
    "studio",
    translate("composer.cloud"),
    translate("composer.otherDevices"),
  ]);
  expect(optionRows()[1]!.querySelector("[data-current]")).not.toBeNull();
});

test("without otherDevices (a started chat, the machine list) the main list has no Other devices row", async () => {
  const { container } = await renderDevices(DEVICES, { otherDevices: false });
  await open(container);
  expect(document.querySelector('.acpmux-env-popover [data-action="otherDevices"]')).toBeNull();
});

// cmux#47677: the Where menu's Cloud row with no run-mode rows (before the host's check answered, a
// chat Cloud isn't offered to) ran New Cloud Machine, which made a machine and a workspace on the
// click. Picking Cloud now makes nothing: no connect, no machine pick.
test("Cloud with no run mode makes nothing: no New Cloud Machine, no machine pick", async () => {
  // A page on its Cloud machine: the row is where the chat runs, and picking it makes nothing.
  const { container, connects, picks } = await renderDevices(DEVICES, { current: "vm-1" });
  await open(container);
  await choose('[data-kind="cloud"]');
  expect(document.querySelector(".acpmux-env-popover")).toBeNull();
  expect(connects).toEqual([]);
  expect(picks).toEqual([]);
});

test("with no run mode and the chat not on Cloud, the list offers no Cloud row that would do nothing", async () => {
  const { container, connects } = await renderDevices(DEVICES);
  await open(container);
  expect(
    document.querySelector('.acpmux-env-popover [data-action="cloud"], .acpmux-env-popover [data-kind="cloud"]'),
  ).toBeNull();
  expect(connects).toEqual([]);
});

// Auto (autoWhereModel.ts; Leo, 2026-11-22: "the selection for auto as an environment choice between
// cloud/local/whatever is the whole point"): a new chat's first row when the page offers it.
function autoChat(picked: boolean, log: string[], mode: RunMode = "persistent") {
  return {
    runMode: {
      mode,
      onMode: (next: RunMode) => void log.push(`mode:${next}`),
      auto: { picked, onPick: (on: boolean) => void log.push(`auto:${on}`), look: "orbit" as const },
    },
  };
}

// cmux#51731: This Mac, Auto, Cloud, Other devices, so Auto reads as the step between the two.
test("Auto sits between This Mac and Cloud in a new chat's list only when the page offers it", async () => {
  const offered = await renderDevices(DEVICES, autoChat(false, []));
  await open(offered.container);
  expect(optionRows().map(rowLabel)).toEqual([
    translate("composer.thisMac"),
    translate("composer.auto"),
    translate("composer.cloud"),
    translate("composer.otherDevices"),
  ]);
  const row = document.querySelector('.acpmux-env-popover [data-kind="auto"]')!;
  expect(row.getAttribute("data-auto-look")).toBe("orbit");
  expect(row.querySelector('.acpmux-auto-icon[data-look="orbit"]')).not.toBeNull();
  expect(row.querySelector("[data-current]")).toBeNull();
});

test("the list has no Auto row without the page's offer", async () => {
  const { container } = await renderDevices(DEVICES, NEW_CHAT);
  await open(container);
  expect(optionRows().map(rowLabel)).not.toContain(translate("composer.auto"));
});

test("picking Auto turns it on, closes the list and focuses the prompt", async () => {
  const log: string[] = [];
  const { container } = await renderDevices(DEVICES, autoChat(false, log));
  await open(container);
  await choose('[data-kind="auto"]');
  expect(log).toEqual(["auto:true"]);
  expect(document.querySelector(".acpmux-env-popover")).toBeNull();
  expect(document.activeElement).toBe(container.querySelector("textarea"));
});

test("Auto picked is the one checked row, and the chip carries its look", async () => {
  const { container } = await renderDevices(DEVICES, autoChat(true, []));
  expect(container.querySelector(".acpmux-location-picker")?.getAttribute("data-auto-look")).toBe("orbit");
  await open(container);
  const checked = [...document.querySelectorAll(".acpmux-env-popover .acpmux-env-row[data-current]")];
  expect(checked.map((row) => row.getAttribute("data-kind"))).toEqual(["auto"]);
});

test("with Auto picked, This Mac turns Auto off and the chat stays here", async () => {
  const local: string[] = [];
  const here = await renderDevices(DEVICES, autoChat(true, local));
  await open(here.container);
  await choose('[data-kind="local"]');
  expect(local).toEqual(["auto:false"]);
  // This Mac was already the machine: no machine pick, the prompt takes focus.
  expect(here.picks).toEqual([]);
  expect(document.activeElement).toBe(here.container.querySelector("textarea"));
});

test("with Auto picked, Cloud turns Auto off and makes Cloud the mode", async () => {
  const log: string[] = [];
  const { container } = await renderDevices(DEVICES, autoChat(true, log));
  await open(container);
  await choose('[data-mode="cloud"]');
  expect(log).toEqual(["auto:false", "mode:cloud"]);
});

// Leo, 2026-12-10: "i think it should just open up to the side of this? and it shuoldn't stretch the base menu
// after opening". Other devices opens beside the main list like a macOS submenu: the main list keeps its rows (and
// so its size and place), → opens it, ← goes back, and Escape closes the whole menu, as a Mac menu's does.
test("Other devices opens to the side; the main list keeps its rows and stays open", async () => {
  const { container } = await renderDevices(DEVICES, NEW_CHAT);
  await open(container);
  const before = mainOptions().map(rowLabel);
  await choose('[data-action="otherDevices"]');
  expect(document.querySelector(".acpmux-env-side.acpmux-env-devices")).not.toBeNull();
  expect(mainOptions().map(rowLabel)).toEqual(before);
  expect(document.querySelector('.acpmux-env-popover [data-action="otherDevices"][data-expanded]')).not.toBeNull();
  // No list replaces the main one, so it has no way back to show.
  expect(document.querySelector('.acpmux-env-popover [data-action="back"]')).toBeNull();
  // The side list takes the keys, so its search and arrows work at once.
  expect(document.activeElement).toBe(document.querySelector(".acpmux-env-side .acpmux-location-search"));
});

test("a click on Agent machines in Other devices opens it beside, and closes neither list before it", async () => {
  const { container } = await renderDevices(WITH_AGENTS, NEW_CHAT);
  await open(container);
  await choose('[data-action="otherDevices"]');
  await choose('[data-action="agentMachines"]');
  expect(document.querySelector('.acpmux-env-popover [data-action="otherDevices"][data-expanded]')).not.toBeNull();
  expect(document.querySelector('.acpmux-env-side [data-action="agentMachines"][data-expanded]')).not.toBeNull();
  expect(document.querySelector(".acpmux-env-agents")).not.toBeNull();
  // ← in Agent machines goes back to Other devices, which keeps the keys.
  await key(document.querySelector(".acpmux-env-agents .acpmux-location-search")!, "ArrowLeft");
  expect(document.querySelector(".acpmux-env-agents")).toBeNull();
  expect(document.activeElement).toBe(
    document.querySelector(".acpmux-env-side.acpmux-env-devices .acpmux-location-search"),
  );
});

test("← in Other devices goes back to the main list, which never closed", async () => {
  const { container } = await renderDevices(DEVICES, NEW_CHAT);
  await open(container);
  await choose('[data-action="otherDevices"]');
  await key(document.querySelector(".acpmux-env-side .acpmux-location-search")!, "ArrowLeft");
  expect(document.querySelector(".acpmux-env-side")).toBeNull();
  expect(document.querySelector('.acpmux-env-popover [data-action="otherDevices"]')).not.toBeNull();
  expect(document.activeElement).toBe(
    document.querySelector(".acpmux-env-popover:not(.acpmux-env-side) .acpmux-location-search"),
  );
});

test("→ on Other devices opens it, and Escape in it closes the whole menu", async () => {
  const { container } = await renderDevices(DEVICES, NEW_CHAT);
  await open(container);
  const field = document.querySelector<HTMLElement>(".acpmux-env-popover .acpmux-location-search")!;
  // Arrow down to Other devices (This Mac, Cloud, Other devices), then →.
  for (let step = 0; step < mainOptions().length; step++) await key(field, "ArrowDown");
  await key(field, "ArrowRight");
  expect(document.querySelector(".acpmux-env-side.acpmux-env-devices")).not.toBeNull();
  await key(document.querySelector(".acpmux-env-side .acpmux-location-search")!, "Escape");
  expect(document.querySelector(".acpmux-env-popover")).toBeNull();
});

test("Machines… heads with a way back to the main list", async () => {
  const { container } = await render("persistent");
  await openMachines(container);
  expect(document.querySelector('.acpmux-env-popover [data-kind="ssh"]')).not.toBeNull();
  await choose('[data-action="back"]');
  expect(document.querySelector('.acpmux-env-popover [data-action="back"]')).toBeNull();
  expect(document.querySelector('.acpmux-env-popover [data-kind="ssh"]')).toBeNull();
  expect(document.querySelector('.acpmux-env-popover [data-mode="cloud"]')).not.toBeNull();
});

test("Move to… heads with a way back to the main list", async () => {
  const { container } = await renderDevices(DEVICES.slice(0, 1), {
    otherDevices: false,
    onOffload: () => undefined,
    offload: "move",
    moveTargets: [
      { id: "vm-dev", label: "dev-box", kind: "cloud" },
      { id: "vm-gpu", label: "gpu-box", kind: "cloud" },
    ],
    onMoveTo: () => undefined,
  });
  await open(container);
  await choose('[data-action="moveTo"]');
  expect(document.querySelector(".acpmux-env-moves")).not.toBeNull();
  await choose('[data-action="back"]');
  expect(document.querySelector(".acpmux-env-moves")).toBeNull();
  expect(document.querySelector('.acpmux-env-popover [data-action="moveTo"]')).not.toBeNull();
});

test("AutoCloud stays the one plain row when no machine targets are available", async () => {
  const { container } = await renderDevices(DEVICES, autoChat(false, []));
  await open(container);
  expect(document.querySelector('.acpmux-env-popover [data-action="autoPlaces"]')).toBeNull();
  expect(document.querySelector('.acpmux-env-popover [data-kind="auto"] .acpmux-env-more-chevron')).toBeNull();
});

// A started chat's Move to… list opens on where the chat runs now, checked: the person sees what
// they are moving from. Picking that row moves nothing and closes the list.
test("Move to… lists where the chat runs now, checked, before its targets; picking it moves nothing", async () => {
  const moves: string[] = [];
  const { container, picks } = await renderDevices(DEVICES.slice(0, 1), {
    otherDevices: false,
    onOffload: () => undefined,
    offload: "move",
    moveTargets: [
      { id: "vm-dev", label: "dev-box", kind: "cloud" },
      { id: "vm-gpu", label: "gpu-box", kind: "cloud" },
    ],
    onMoveTo: (id) => moves.push(id),
  });
  await open(container);
  await choose('[data-action="moveTo"]');
  expect(optionRows().map(rowLabel)).toEqual(["This Mac", "dev-box", "gpu-box"]);
  const here = document.querySelector<HTMLElement>('.acpmux-env-moves [data-action="moveHere"]')!;
  expect(here.hasAttribute("data-current")).toBe(true);
  expect(here.querySelector(".acpmux-location-check svg")).not.toBeNull();
  expect(document.querySelectorAll(".acpmux-env-moves [data-current]").length).toBe(1);
  await choose('[data-action="moveHere"]');
  expect(document.querySelector(".acpmux-env-popover")).toBeNull();
  expect(moves).toEqual([]);
  expect(picks).toEqual([]);
});

test("a target picked from Move to… still moves the chat there", async () => {
  const moves: string[] = [];
  const { container } = await renderDevices(DEVICES.slice(0, 1), {
    otherDevices: false,
    onOffload: () => undefined,
    offload: "move",
    moveTargets: [
      { id: "vm-dev", label: "dev-box", kind: "cloud" },
      { id: "vm-gpu", label: "gpu-box", kind: "cloud" },
    ],
    onMoveTo: (id) => moves.push(id),
  });
  await open(container);
  await choose('[data-action="moveTo"]');
  await choose('[data-action="moveTarget"]');
  expect(moves).toEqual(["vm-dev"]);
});

// The Environment dropdown lists a fixed set of places, so it keeps its fit: no resize grips, and a
// size kept under its old name does not apply. Only lists that grow (models, folders) resize.
test("the Environment dropdown has no resize grips and ignores a kept size", async () => {
  const { setPopupSize } = await import("../../ui/PopupResize");
  setPopupSize("composer.environment", { width: 300, height: 220 });
  try {
    const { container } = await render("persistent");
    await open(container);
    const popup = document.querySelector<HTMLElement>(".acpmux-env-popover")!;
    expect(popup).not.toBeNull();
    expect(popup.querySelector(".ui-popup-resize")).toBeNull();
    expect(popup.style.width).not.toContain("300px");
    expect(popup.style.height).not.toContain("220px");
  } finally {
    setPopupSize("composer.environment", { width: undefined, height: undefined });
  }
});

// Leo, 2026-11-27: "just bring it back to this mac / autocloud / cloud / remote or whatever it was
// before". With agent machines listed, the main list stays This Mac, AutoCloud, Cloud, Other devices;
// Other devices holds the person's own machines, then Agent machines, whose list opens to the side.
const WITH_AGENTS = [
  ...DEVICES,
  { id: "lane-1", label: "lane-1", kind: "ssh" as const, connected: true, group: "agent" as const },
  { id: "lane-2", label: "lane-2", kind: "ssh" as const, connected: true, group: "agent" as const },
];

test("Auto keeps its own row and agent machines sit behind Other devices, not inline", async () => {
  const { container } = await renderDevices(WITH_AGENTS, autoChat(false, []));
  await open(container);
  expect(optionRows().map(rowLabel)).toEqual([
    translate("composer.thisMac"),
    translate("composer.auto"),
    translate("composer.cloud"),
    translate("composer.otherDevices"),
  ]);
  expect(document.querySelector(".acpmux-env-popover [data-indent]")).toBeNull();
  await choose('[data-action="otherDevices"]');
  expect(sideOptions().map(rowLabel)).toEqual([
    "gpu-box",
    "studio",
    "laptop",
    translate("composer.agentMachines"),
    translate("composer.addMachine"),
  ]);
  await choose('[data-action="agentMachines"]');
  await settle();
  // The main list stays open under it.
  expect(document.querySelector('.acpmux-env-popover [data-action="agentMachines"][data-expanded]')).not.toBeNull();
  const side = document.querySelector(".acpmux-env-agents")!;
  expect(side).not.toBeNull();
  expect([...side.querySelectorAll(".acpmux-menu-label")].map((label) => label.textContent)).toEqual([
    "lane-1",
    "lane-2",
  ]);
});

// A new chat's Other devices lists the person's Cloud machines inline (cloudDevices); only agent machines sit behind
// Agent machines. Probe run 46610764642 (2026-12-01): a kept Cloud machine was only in the side list, so a cold start
// with the Cloud API down showed it two clicks deep.
// Cloud chats' machines are not the person's devices (Austin, 2026-12-07: "these are not my other devices these are
// all the cloud machines ... prioritize the other devices that the user has first ... these are also NOT
// environments"): own devices lead under Your devices, Cloud machines follow under their own heading with no
// "Cloud" line on each row, and the search names devices.
test("Other devices puts the person's devices first and Cloud machines in their own section", async () => {
  const clouds = [
    "74413-clippy",
    "cloud-chats-2",
    "cloud-chats-5",
    "cloud-chats-7",
    "cloud-chats-9",
    "cloud-chats-11",
  ].map((name) => ({ id: name, label: name, kind: "cloud" as const, connected: true }));
  const { container } = await renderDevices([...clouds, ...DEVICES], {
    ...autoChat(false, []),
    cloudDevices: true,
  });
  await open(container);
  // The row's count is the person's own devices, not every Cloud machine.
  const devicesRow = document
    .querySelector('.acpmux-env-popover [data-action="otherDevices"]')!
    .closest(".acpmux-menu-item")!;
  // studio, gpu-box and laptop (still dialing, which draws as ready); never the seven Cloud machines.
  expect(devicesRow.querySelector(".acpmux-env-count")?.textContent).toBe("3");
  await choose('[data-action="otherDevices"]');
  const labels = sideOptions().map(rowLabel);
  const firstCloud = labels.indexOf("74413-clippy");
  for (const device of ["studio", "laptop", "gpu-box"]) expect(labels.indexOf(device), device).toBeLessThan(firstCloud);
  expect(labels.indexOf("vm-1")).toBeGreaterThan(firstCloud);
  const sections = [...document.querySelectorAll(".acpmux-env-popover.acpmux-env-devices [data-section]")].map(
    (row) => [row.querySelector(".acpmux-menu-label")?.textContent, row.getAttribute("data-section")],
  );
  expect(sections).toEqual([
    [labels[0], translate("composer.yourDevices")],
    ["74413-clippy", translate("composer.cloudMachines")],
  ]);
  const cloudRow = optionRows().find((row) => rowLabel(row) === "cloud-chats-2")!;
  expect(cloudRow.querySelector(".acpmux-menu-description")).toBeNull();
  const deviceRow = optionRows().find((row) => rowLabel(row) === "gpu-box")!;
  expect(deviceRow.querySelector(".acpmux-menu-description")?.textContent).toBe(translate("composer.envSSH"));
  expect(document.querySelector(".acpmux-env-popover.acpmux-env-devices input")?.getAttribute("placeholder")).toBe(
    translate("composer.deviceSearch"),
  );
});

test("Other devices lists Cloud machines inline, agent machines behind their row", async () => {
  // A kept (last seen) Cloud machine row, as cloudMachineRows builds it: not connected, carrying its machine.
  const cloud = {
    id: "cloud-machine:m-1",
    label: "my-cloud-box",
    kind: "cloud" as const,
    connected: false,
    cloudMachine: { id: "m-1", name: "my-cloud-box", stage: "running" },
  } as ComponentProps<typeof EnvironmentPicker>["environments"][number];
  const { container } = await renderDevices([...WITH_AGENTS, cloud], {
    ...autoChat(false, []),
    cloudDevices: true,
    cloudLastSeenAt: Date.now() - 60_000,
  });
  await open(container);
  await choose('[data-action="otherDevices"]');
  const rows = optionRows().map(rowLabel);
  expect(rows).toContain("my-cloud-box");
  expect(rows.indexOf("my-cloud-box")).toBeLessThan(rows.indexOf(translate("composer.agentMachines")));
  await choose('[data-action="agentMachines"]');
  await settle();
  const side = document.querySelector(".acpmux-env-agents")!;
  expect([...side.querySelectorAll(".acpmux-menu-label")].map((label) => label.textContent)).toEqual([
    "lane-1",
    "lane-2",
  ]);
});

// cmux#82714: a started chat on This Mac with no move and no Cloud row had a one-row list, This Mac itself, and a
// press drew it as a popover over the prompt that changed nothing. With nothing to pick, no press or shortcut opens
// one, and the face says so (no chevron, data-nothing-to-pick); Machines… stays on the right-click menu.
test("a list holding only the row already picked opens no popover over the prompt", async () => {
  const { container } = await renderDevices([DEVICES[0]!, DEVICES[1]!], { otherDevices: false });
  const picker = container.querySelector(".acpmux-location-picker")!;
  expect(picker.hasAttribute("data-nothing-to-pick")).toBe(true);
  await open(container);
  expect(document.querySelector(".acpmux-env-popover")).toBeNull();
  expect(container.querySelector(".acpmux-location-button")?.getAttribute("aria-expanded")).toBe("false");
  await act(async () => void openPicker("Computer"));
  await settle();
  expect(document.querySelector(".acpmux-env-popover")).toBeNull();
  // Every machine is still a pick through Machines… on the right-click menu.
  await openMachines(container);
  expect(optionRows().map(rowLabel)).toEqual([translate("composer.thisMac"), "studio"]);
});

test("a list with another row to pick still opens", async () => {
  const { container } = await renderDevices([DEVICES[0]!, DEVICES[1]!], { current: "studio", otherDevices: false });
  expect(container.querySelector(".acpmux-location-picker")?.hasAttribute("data-nothing-to-pick")).toBe(false);
  await open(container);
  expect(optionRows().map(rowLabel)).toEqual([translate("composer.thisMac"), "studio"]);
});

// The face of a control with nothing to pick hides only its chevron (its own class), never the machine icon beside
// it, which also wears `ui-ghost-icon` (EnvironmentIcon, ComputerIcon).
test("nothing to pick hides the chevron alone, not the machine icon", () => {
  const css = readFileSync(join(import.meta.dir, "composerLocation.css"), "utf8");
  const rules = css.split("}").filter((rule) => rule.includes("[data-nothing-to-pick]") && rule.includes("display: none"));
  expect(rules.length).toBe(1);
  expect(rules[0]).toContain("> .acpmux-location-chevron");
  expect(rules[0]).not.toContain(".ui-ghost-icon");
  const face = readFileSync(join(import.meta.dir, "ComposerContext.tsx"), "utf8");
  expect(face).toContain('className="ui-ghost-icon acpmux-location-chevron"');
});
