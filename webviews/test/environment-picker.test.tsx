// The environment picker (preview, Settings > Advanced > Labs `labs.previewFeatures`): the composer
// location row's computer control becomes one searchable list of where a chat runs, as Claude's
// desktop app has it: Local, SSH and Cloud sections, ⌥⌘1–9 on the first nine rows, and New
// environment at the bottom, which opens the host's SSH connect flow; New Cloud Machine ends the
// Cloud section and opens the host's create flow. It defaults to this computer. The machines come
// from acpmux (`_acpmux/status` peers, by URL scheme, and the hosts its chats ran on); with
// previews off the row keeps its plain Computer menu.
import { afterAll, afterEach, beforeAll, beforeEach, expect, test, jest } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
import { labelExposure } from "./support/labelExposure";
import { factsCardText } from "./support/factsCard";

const { translate: t } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));
const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "HTMLInputElement",
  "Element",
  "Node",
  "MouseEvent",
  "KeyboardEvent",
  "InputEvent",
  "FocusEvent",
  "PointerEvent",
  "Event",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getSelection",
  "addEventListener",
  "removeEventListener",
  "dispatchEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;
/// How often the picker asked the host to read the machines again (`onRefreshMachines`).
let refreshes = 0;
let updateProps: (extra: Record<string, unknown>) => Promise<void>;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.assign(scope, {
    ...proseMirrorGlobals(dom.window as unknown as Window & typeof globalThis),
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    InputEvent: dom.window.InputEvent,
    FocusEvent: dom.window.FocusEvent,
    PointerEvent: dom.window.MouseEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    localStorage: dom.window.localStorage,
    // The New Tab field is the composer's Markdown field (ProseMirror): it reads the selection and
    // its editor (Milkdown) signals its own steps with this window's CustomEvent on the global
    // event target, so that target is this window too.
    addEventListener: dom.window.addEventListener.bind(dom.window),
    removeEventListener: dom.window.removeEventListener.bind(dom.window),
    dispatchEvent: dom.window.dispatchEvent.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

// These pickers are a signed-in account's: the signed-out Sign in for Cloud row is
// environment-picker-cloud-machines.test.tsx's.
beforeEach(async () => {
  (await import("../src/agent-session/acpmux/cloudMachines")).setCloudMachinesForTestAccount(true);
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
});

afterAll(async () => {
  (await import("../src/agent-session/acpmux/cloudMachines")).setCloudMachinesForTestAccount(undefined);
  await teardownDom(saved, { window: dom.window, scope });
});

// What `_acpmux/status` reports (cmux-tui/crates/acpmux/src/peer.rs Peer::summary): an `ssh://`
// peer and a `wss://` one.
const status = {
  peers: [
    { name: "gpu-box", url: "ssh://dev@gpu-box", connected: true },
    { name: "cloud-1", url: "wss://cloud-1.cmux.dev/acp", connected: true },
  ],
};

// The same reply after the app's relay filters it (AcpmuxPaneMethods.replyShapes): only each
// peer's name and the scheme of its URL reach the page.
const relayedStatus = {
  peers: [
    { name: "gpu-box", transport: "ssh", connected: true },
    { name: "cloud-1", transport: "wss", connected: false },
  ],
};

async function mount(environments: boolean, extra: Record<string, unknown> = {}) {
  const { createRoot } = await import("react-dom/client");
  const { ComposerContext } = await import("../src/agent-session/acpmux/ComposerContext");
  const { peerKindsFromStatus, peerConnectedFromStatus } = await import("../src/agent-session/acpmux/environments");
  const calls: unknown[][] = [];
  refreshes = 0;
  const props = {
    environments,
    summary: { sessionId: "", harness: "claude", host: "This Mac", hostKind: "local" },
    sessions: [
      { sessionId: "a", cwd: "/home/dev/model", host: "gpu-box", peer: "gpu-box", updatedAt: 0 },
      {
        sessionId: "b",
        cwd: "/home/you/cache",
        host: "build-cloud",
        hostKind: "cloud",
        updatedAt: 0,
      },
    ],
    peers: status.peers.map((peer) => peer.name),
    peerKinds: peerKindsFromStatus(relayedStatus),
    peerConnected: peerConnectedFromStatus(relayedStatus),
    onRefreshMachines: () => refreshes++,
    localName: "cosmic-gray",
    projectChoices: [{ cwd: "/Users/you/src/cmux", label: "cmux" }],
    onProject: (cwd: string, peer?: string) => calls.push(["project", cwd, peer]),
    onConnect: (kind: string) => calls.push(["connect", kind]),
    // The picker's own behaviour (its rows, ⌥⌘1–9, search, moves) is the combined control's; the
    // shipped strip (Project | Where | Machine) is "Leo's menu" below, which mounts `where-machine`.
    stripLayout: "combined",
    ...extra,
  } as unknown as Parameters<typeof ComposerContext>[0];
  root = createRoot(host);
  // The composer this row heads: ⌥⌘1–9 work while its field has focus.
  updateProps = async (extra) => {
    Object.assign(props, extra);
    await act(async () =>
      root!.render(
        <form className="acpmux-composer">
          <ComposerContext {...props} />
          <textarea aria-label="Prompt" />
        </form>,
      ),
    );
  };
  await updateProps({});
  return calls;
}

const doc = () => dom.window.document;
const computerButton = () =>
  [...host.querySelectorAll<HTMLButtonElement>(".acpmux-location-button")].find((button) =>
    [t("composer.computer"), t("composer.computer")].some((name) =>
      (button.getAttribute("aria-label") ?? "").startsWith(name + ":"),
    ),
  );
const rows = () => [...doc().querySelectorAll<HTMLElement>(".acpmux-env-popover .acpmux-menu-item")];
const machineRows = () => rows().filter((row) => row.querySelector(".acpmux-env-row:not(.acpmux-env-new)"));
const newRows = () => rows().filter((row) => row.querySelector(".acpmux-env-new"));
const rowText = (row: HTMLElement) => row.textContent?.replace(/\s+/g, " ").trim() ?? "";

async function openPicker(init: { altKey?: boolean } = {}) {
  const button = computerButton();
  expect(button, "no computer control").toBeTruthy();
  await act(async () => {
    button!.dispatchEvent(new dom.window.MouseEvent("pointerdown", { bubbles: true, ...init }));
    button!.click();
  });
}

/// Every machine: Machines… on the control's right-click menu (the main list is This Mac and Cloud).
async function openMachines() {
  await act(async () =>
    computerButton()!.dispatchEvent(
      new dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 10, clientY: 10 }),
    ),
  );
  const item = [...doc().querySelectorAll<HTMLElement>('[role="menu"] [role="menuitem"]')].find(
    (candidate) => candidate.textContent === t("composer.machinesList"),
  );
  expect(item, "no Machines… item").toBeTruthy();
  await act(async () => item!.click());
}

/// The machine list's Unavailable row (the machines acpmux has not reached for a while), if shown.
const unavailableRow = () => doc().querySelector<HTMLElement>('.acpmux-env-popover [data-action="unavailable"]');
/// Opens the Unavailable group in place: its machines join the end of the list.
async function openUnavailable() {
  const row = unavailableRow()?.closest<HTMLElement>(".acpmux-menu-item");
  expect(row, "no Unavailable row").toBeTruthy();
  await act(async () => row!.click());
}

async function type(text: string) {
  const field = doc().querySelector<HTMLInputElement>(".acpmux-env-popover input");
  expect(field, "no search field").toBeTruthy();
  const setValue = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setValue.call(field, text);
    field!.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
}

// Typing as a person does: Base UI auto-highlights only on an input event with an `inputType`.
async function typeKeys(text: string) {
  const field = doc().querySelector<HTMLInputElement>(".acpmux-env-popover input")!;
  const setValue = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
  for (const data of text) {
    await act(async () => {
      setValue.call(field, field.value + data);
      field.dispatchEvent(new dom.window.InputEvent("input", { bubbles: true, inputType: "insertText", data }));
    });
  }
  return field;
}

async function press(target: Element, init: KeyboardEventInit) {
  await act(async () => {
    target.dispatchEvent(new dom.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init }));
  });
}

/// A connect choice's name, without the one-line description New Cloud Machine carries.
const choiceLabel = (button: Element) => button.querySelector(".acpmux-menu-label")?.textContent ?? button.textContent;

test("a peer's transport reads the same from the relayed reply and the daemon's own", async () => {
  const { peerKindsFromStatus } = await import("../src/agent-session/acpmux/environments");
  const kinds: Record<string, "ssh" | "cloud"> = { "gpu-box": "ssh", "cloud-1": "cloud" };
  expect(peerKindsFromStatus(relayedStatus)).toEqual(kinds);
  expect(peerKindsFromStatus(status)).toEqual(kinds);
  expect(peerKindsFromStatus({ peers: [{ name: "bare" }] })).toEqual({ bare: "cloud" });
  expect(
    peerKindsFromStatus({
      peers: [
        { name: "macbook-pro-189", where: "device", via: "hub", connected: true },
        { name: "cloud-chats-11", where: "cloud", via: "hub", connected: true },
      ],
    }),
  ).toEqual({ "macbook-pro-189": "ssh", "cloud-chats-11": "cloud" });
});

test("a peer's connected flag reads the same from the relayed reply and the daemon's own", async () => {
  const { peerConnectedFromStatus } = await import("../src/agent-session/acpmux/environments");
  const connected = { "gpu-box": true, "cloud-1": false };
  expect(peerConnectedFromStatus(relayedStatus)).toEqual(connected);
  expect(
    peerConnectedFromStatus({
      peers: [...status.peers.slice(0, 1), { ...status.peers[1], connected: false }],
    }),
  ).toEqual(connected);
  // An older acpmux or relay that sends no flag (or not a boolean) says nothing about the machine.
  expect(peerConnectedFromStatus({ peers: [{ name: "bare" }, { name: "odd", connected: 1 }] })).toEqual({});
});

test("each remote machine shows whether it is connected, read again as the list opens; this Mac shows none", async () => {
  await mount(true);
  expect(refreshes).toBe(0);
  await openMachines();
  expect(refreshes).toBe(1);
  // cloud-1 is not connected and an older daemon says no more: it waits under Unavailable.
  await openUnavailable();
  const states = machineRows().map((row) => {
    const mark = row.querySelector(".acpmux-env-status");
    const state = row.querySelector(".acpmux-env-state");
    return mark ? [mark.getAttribute("data-connected"), mark.textContent] : state ? ["state", state.textContent] : null;
  });
  expect(states).toEqual([
    null,
    ["true", t("composer.envConnected")],
    // A Cloud chat's host acpmux does not list: nothing is known, so nothing is claimed.
    null,
    // Not connected: greyed, under Unavailable at the end, saying so, and not a pick.
    ["state", t("composer.envNotConnected")],
  ]);
});

test("previews off: the row keeps its plain Computer menu", async () => {
  await mount(false);
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: cosmic-gray`);
  await openPicker();
  expect(doc().querySelector(".acpmux-env-popover")).toBeNull();
});

for (const environments of [false, true]) {
  // Base UI retains a closed popup during its exit transition; only an open popup can cover the ask.
  const menu = () =>
    doc().querySelector(
      environments ? ".acpmux-env-popover:not([data-closed])" : ".acpmux-location-menu:not([data-closed])",
    );
  test(`trust question closes an open destination picker (previews ${environments})`, async () => {
    await mount(environments);
    await openPicker();
    expect(menu()).not.toBeNull();
    await updateProps({ closeOnTrustAsk: true });
    expect(menu()).toBeNull();
    expect(computerButton()?.getAttribute("aria-expanded")).toBe("false");
    await openPicker();
    expect(menu()).toBeNull();
    await updateProps({ closeOnTrustAsk: false });
    await openPicker();
    expect(menu()).not.toBeNull();
  });
  for (const via of ["trigger", "opener"] as const) {
    test(`trust question prevents destination picker mounting via ${via} (previews ${environments})`, async () => {
      await mount(environments, { closeOnTrustAsk: true });
      const { flushSync } = await import("react-dom");
      const { openPicker: openRegisteredPicker } = await import("../src/agent-session/acpmux/pickerOpeners");
      const selector = environments ? ".acpmux-env-popover" : ".acpmux-location-menu";
      // Record even a node inserted and removed in the same commit/effect flush. Checking only
      // the final open state misses the popup stealing focus and refreshing before it closes.
      const observer = new dom.window.MutationObserver(() => {});
      observer.observe(doc().body, { childList: true, subtree: true });
      try {
        await act(async () => {
          flushSync(() => {
            if (via === "trigger") computerButton()!.click();
            else expect(openRegisteredPicker("Computer")).toBe(true);
          });
          // Assert before the outer act flush; mutation records also catch anything flushSync flushed.
          expect(Boolean(doc().querySelector(selector))).toBe(false);
          expect(refreshes).toBe(0);
          const insertedPopup = observer
            .takeRecords()
            .some((record) =>
              [...record.addedNodes].some(
                (node) =>
                  node instanceof dom.window.Element && (node.matches(selector) || node.querySelector(selector)),
              ),
            );
          expect(insertedPopup).toBe(false);
        });
        expect(Boolean(doc().querySelector(selector))).toBe(false);
        expect(refreshes).toBe(0);
      } finally {
        observer.disconnect();
      }
    });
  }
}

// A fresh home must offer setup without enabling the environments preview. The same
// plain Computer menu is usable from an existing local chat; its machine stays fixed.
for (const started of [false, true]) {
  test(`previews off: ${started ? "a local chat" : "a new chat"} with no other computers offers setup`, async () => {
    const calls = await mount(false, {
      started,
      sessions: [],
      peers: [],
      cloudMachines: [],
      summary: { sessionId: started ? "local-chat" : "", harness: "claude", hostKind: "local" },
    });
    await openPicker();
    const actions = () => [...doc().querySelectorAll<HTMLButtonElement>(".acpmux-location-choose")];
    expect(actions().map(choiceLabel)).toEqual([t("composer.addComputer"), t("composer.newCloudMachine")]);
    await act(async () => actions()[0]!.click());
    expect(calls).toEqual([["connect", "addMachine"]]);
    await openPicker();
    await act(async () => actions()[1]!.click());
    expect(calls).toEqual([
      ["connect", "addMachine"],
      ["connect", "cloud"],
    ]);
    expect(doc().querySelector(".acpmux-env-popover")).toBeNull();
  });
}

test("previews off: New Tab does not add setup beside existing computers", async () => {
  await mount(false, { connectOnlyWhenEmpty: true });
  await openPicker();
  expect(doc().querySelector(".acpmux-location-choose")).toBeNull();
});

test("previews off: an existing remote computer keeps the current connection footer", async () => {
  await mount(false);
  await openPicker();
  expect([...doc().querySelectorAll(".acpmux-location-choose")].map(choiceLabel)).toEqual([
    t("composer.connectSSH"),
    t("composer.newCloudMachine"),
  ]);
});

test("Machines…: every machine, This Mac first, numbered ⌥⌘1–9, defaulting to this computer", async () => {
  await mount(true);
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: ${t("composer.thisMac")}`);
  await openMachines();
  await openUnavailable();
  const shown = machineRows();
  expect(shown.map((row) => row.querySelector(".acpmux-menu-label")?.textContent)).toEqual([
    t("composer.thisMac"),
    "gpu-box",
    "build-cloud",
    "cloud-1",
  ]);
  // This Mac's row says "This Mac"; this Mac's own name shows on the row's hover card.
  expect(await factsCardText(shown[0]!.querySelector(".acpmux-env-row")!)).toBe("cosmic-gray");
  // The machine that is not connected takes no shortcut.
  expect(shown.map((row) => row.querySelector(".acpmux-env-key")?.textContent)).toEqual([
    "⌥⌘1",
    "⌥⌘2",
    "⌥⌘3",
    undefined,
  ]);
  expect(shown.map((row) => row.querySelector(".acpmux-env-row")!.hasAttribute("data-current"))).toEqual([
    true,
    false,
    false,
    false,
  ]);
  // The machine list is machines only, and the row that opens the unavailable ones: Cloud is the main list's.
  expect(newRows().map((row) => row.querySelector("[data-action]")?.getAttribute("data-action"))).toEqual([
    "unavailable",
  ]);
});

// Leo, 2026-10-30, on a chat seeded onto a Cloud machine: "the ui is so bad in general for this tho".
// The host's `machineName` named the Cloud machine (`kind-aqua-sandpiper`), the page titled This Mac
// with it, and this Mac (cosmic-gray) was listed nowhere. This Mac is always this Mac's own name.
test("a Cloud machine is never This Mac's row, and This Mac keeps this Mac's name", async () => {
  const { thisMacName } = await import("../src/agent-session/acpmux/environments");
  const cloudChat = { sessionId: "", harness: "claude", host: "kind-aqua-sandpiper", hostKind: "cloud" };
  for (const [host, localMachineName, tooltip] of [
    ["current", "cosmic-gray", "cosmic-gray"],
    // A host that predates `localMachineName` sends the chat's machine as `machineName`.
    ["older", undefined, ""],
  ] as const) {
    act(() => root?.unmount());
    await mount(true, {
      summary: cloudChat,
      sessions: [{ sessionId: "c", cwd: "/root/work", host: "kind-aqua-sandpiper", hostKind: "cloud", updatedAt: 0 }],
      localName: thisMacName(localMachineName, "kind-aqua-sandpiper", cloudChat),
    });
    await openPicker();
    const local = machineRows().filter((row) => row.querySelector('.acpmux-env-row[data-kind="local"]'));
    expect(
      local.map((row) => row.querySelector(".acpmux-menu-label")?.textContent),
      host,
    ).toEqual([t("composer.thisMac")]);
    expect(await factsCardText(local[0]!.querySelector(".acpmux-env-row")!), host).toBe(tooltip);
    // The Cloud machine is one of the other machines, after This Mac and Cloud, and the chat's pick.
    const sandpiper = machineRows().find((row) => rowText(row).startsWith("kind-aqua-sandpiper"))!;
    expect(sandpiper.querySelector(".acpmux-env-row")!.getAttribute("data-kind"), host).toBe("cloud");
    expect(machineRows().indexOf(sandpiper), host).toBeGreaterThan(0);
    expect(sandpiper.querySelector(".acpmux-env-row")!.hasAttribute("data-current"), host).toBe(true);
    await press(doc().querySelector(".acpmux-env-popover input")!, { key: "Escape" });
  }
});

test("This Mac's name is the host's own name, never the machine a seeded chat runs on", async () => {
  const { thisMacName } = await import("../src/agent-session/acpmux/environments");
  expect(thisMacName("cosmic-gray", "kind-aqua-sandpiper", { peer: "kind-aqua-sandpiper" })).toBe("cosmic-gray");
  // An older host: `machineName` is the chat's peer or Cloud host, so it is not this Mac's.
  expect(thisMacName(undefined, "kind-aqua-sandpiper", { peer: "kind-aqua-sandpiper" })).toBeUndefined();
  expect(
    thisMacName(undefined, "kind-aqua-sandpiper", { hostKind: "cloud", host: "kind-aqua-sandpiper" }),
  ).toBeUndefined();
  // An older host with a chat on this Mac: its `machineName` is this Mac's.
  expect(thisMacName(undefined, "cosmic-gray", { hostKind: "local", host: "cosmic-gray" })).toBe("cosmic-gray");
  expect(thisMacName(undefined, undefined)).toBeUndefined();
});

// cmux#47677 (#47734): picking Cloud only names where a new chat runs, so with no new chat to point there
// (no `runMode`) the list has no Cloud row and nothing in it opens New Cloud Machine (that stays on the
// right-click menu).
test("with no new chat, the list has no Cloud row and opens no New Cloud Machine flow", async () => {
  const calls = await mount(true, {
    sessions: [{ sessionId: "a", cwd: "/home/dev/model", host: "gpu-box", peer: "gpu-box", updatedAt: 0 }],
    peers: ["gpu-box"],
    peerKinds: { "gpu-box": "ssh" },
  });
  await openPicker();
  expect(machineRows().some((row) => row.querySelector('.acpmux-env-row[data-kind="cloud"]'))).toBe(false);
  expect(labels()).not.toContain(t("composer.cloud"));
  expect(labels()).not.toContain(t("composer.newCloudMachine"));
  for (const row of newRows()) await act(async () => row.click());
  expect(calls.filter((call) => call[0] === "connect" && call[1] === "cloud")).toEqual([]);
});

/// Six SSH machines besides the ones `mount` lists: a list long enough for its search field.
const boxes = ["atlas", "birch", "cedar", "dune", "elm", "fern"];
const longList = {
  peers: [...status.peers.map((peer) => peer.name), ...boxes],
  peerKinds: { "gpu-box": "ssh", "cloud-1": "cloud", ...Object.fromEntries(boxes.map((name) => [name, "ssh"])) },
};

test("a long list's search field filters by name and section, keeping each machine's shortcut", async () => {
  await mount(true, longList);
  await openMachines();
  await type("cloud");
  const shown = machineRows();
  expect(shown.map((row) => rowText(row))).toEqual(["build-cloud⌥⌘9", `cloud-1${t("composer.envNotConnected")}`]);
  // Cloud is the main list's row, never the machine list's.
  expect(newRows()).toHaveLength(0);
});

test("⌥⌘2 in the composer picks the second environment and its folder there", async () => {
  const calls = await mount(true);
  const prompt = host.querySelector("textarea")!;
  prompt.focus();
  // Option changes `key` on a Mac; the physical digit is `code`.
  await press(prompt, { key: "™", code: "Digit2", altKey: true, metaKey: true });
  expect(calls).toEqual([["project", "/home/dev/model", "gpu-box"]]);
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: gpu-box`);
});

test("⌥⌘ digits do nothing while focus is outside the composer", async () => {
  const calls = await mount(true);
  await press(doc().body, { key: "™", code: "Digit2", altKey: true, metaKey: true });
  expect(calls).toEqual([]);
});

test("each connect choice runs its own host action", async () => {
  const { CONNECT_ACTIONS } = await import("../src/agent-session/acpmux/environments");
  // Open Cloud… opens the Cloud page, whose Sizes and Plans view lists the plan's sizes.
  expect(CONNECT_ACTIONS).toEqual({
    ssh: "remote.connect",
    cloud: "newCloudMachine",
    cloudSignIn: "palette.auth.signIn",
    cloudPage: "palette.openCloudPane",
    addMachine: "device.add",
    move: "cloudMove",
    bringBack: "cloudBringBack",
    phone: "palette.mobileConnect",
  });
});

// A started chat's computer is fixed, so its picker lists no other machine to pick: it shows where
// the chat runs and the one move that chat can make, the same action as the tab's right-click menu.
// Which move applies is the app's call (`pane.tabState` `moves`, from that menu), never the page's.
const startedOn = (hostKind: "local" | "cloud" | "ssh") => ({
  started: true,
  onProject: undefined,
  onOffload: undefined as unknown,
  offloads: (hostKind === "local" ? ["move"] : hostKind === "cloud" ? ["bringBack"] : []) as unknown,
  summary:
    hostKind === "local"
      ? {
          sessionId: "s",
          harness: "claude",
          host: "This Mac",
          hostKind: "local",
          cwd: "/Users/you/src/cmux",
        }
      : hostKind === "cloud"
        ? {
            sessionId: "s",
            harness: "claude",
            host: "build-cloud",
            hostKind: "cloud",
            cwd: "/home/you/cache",
          }
        : {
            sessionId: "s",
            harness: "claude",
            host: "gpu-box",
            peer: "gpu-box",
            hostKind: "remote",
            cwd: "/home/dev/model",
          },
});

async function mountStarted(hostKind: "local" | "cloud" | "ssh", offload = true, offloads?: string[]) {
  const calls: unknown[][] = [];
  const extra = startedOn(hostKind);
  if (offloads) extra.offloads = offloads;
  if (offload) extra.onOffload = (kind: string) => calls.push(["offload", kind]);
  const mounted = await mount(true, extra);
  return { calls, mounted };
}

test("a started chat on this Mac: the picker shows this Mac and Move to Cloud, which runs the move", async () => {
  const { calls, mounted } = await mountStarted("local");
  await openPicker();
  expect(machineRows().map(rowText)).toEqual([expect.stringContaining(t("composer.thisMac"))]);
  // One line: no account of what the move does under it.
  expect(newRows().map(rowText)).toEqual([t("composer.moveToCloud")]);
  await act(async () => newRows()[0]!.click());
  expect(doc().querySelector(".acpmux-env-popover")).toBeNull();
  expect(calls).toEqual([["offload", "move"]]);
  expect(mounted).toEqual([]);
});

test("a move the app would refuse is greyed with its reason and a pick runs nothing", async () => {
  // Move to Cloud on a chat with no first message was offered, and its click did nothing on screen.
  const reason = "Send a first message, then move this chat.";
  const calls: unknown[][] = [];
  await mount(true, {
    ...startedOn("local"),
    onOffload: (kind: string) => calls.push(["offload", kind]),
    offloadReasons: { move: reason },
  });
  await openPicker();
  const row = newRows()[0]!;
  expect(row.querySelector(".acpmux-menu-label")?.textContent).toBe(t("composer.moveToCloud"));
  expect(row.querySelector(".acpmux-menu-description")?.textContent).toBe(reason);
  const drawn = row.querySelector(".acpmux-env-row") ?? row;
  expect(drawn.getAttribute("aria-disabled")).toBe("true");
  // The reason shows under the row, so the row has no tooltip.
  expect(drawn.getAttribute("title")).toBeNull();
  await act(async () => row.click());
  expect(calls).toEqual([]);
  expect(doc().querySelector(".acpmux-env-popover")).not.toBeNull();
});

test("a started Cloud chat: the picker opens on its machine card, then Bring Back Local under Continue on", async () => {
  const { calls } = await mountStarted("cloud");
  await openPicker();
  // The machine card names the machine (MachineCard.tsx); its own row is no longer listed.
  expect(doc().querySelector(".acpmux-env-popover .acpmux-machine-card-name")?.textContent).toBe("build-cloud");
  expect(machineRows()).toEqual([]);
  expect(newRows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent)).toEqual([
    t("composer.bringBackLocal"),
  ]);
  expect(newRows()[0]!.querySelector(".acpmux-env-row")?.getAttribute("data-card-section")).toBe(
    t("machineCard.continueOn"),
  );
  await act(async () => newRows()[0]!.click());
  expect(calls).toEqual([["offload", "bringBack"]]);
});

// Leo, 2026-11-10: "the whole \"move to cloud\" deserves a proper \"move to other cloud\" (by cloud i mean
// vm for now) and \"move to local\"". One Move to… row opens every place the chat can go.
test("Move to…: a chat on this Mac with two Cloud machines lists them, and a pick moves it there", async () => {
  const moved: string[] = [];
  const offloaded: unknown[] = [];
  await mount(true, {
    ...startedOn("local"),
    onOffload: (kind: string) => offloaded.push(kind),
    moveTargets: [
      { id: "vm-dev", label: "dev-box", kind: "cloud" },
      { id: "vm-gpu", label: "gpu-box", kind: "cloud" },
    ],
    onMoveTo: (id: string) => moved.push(id),
  });
  await openPicker();
  // One row in place of Move to Cloud: the list stays two lines.
  expect(newRows().map(rowText)).toEqual([t("composer.moveToMenu")]);
  await act(async () => newRows()[0]!.click());
  // It opens the targets in place; nothing moved yet.
  expect(doc().querySelector(".acpmux-env-popover.acpmux-env-moves")).not.toBeNull();
  // The list opens with where the chat runs now, then its targets (#52646).
  expect(newRows().map(rowText)).toEqual([t("composer.thisMac"), "dev-box", "gpu-box"]);
  expect(moved).toEqual([]);
  await act(async () => newRows()[2]!.click());
  expect(moved).toEqual(["vm-gpu"]);
  expect(offloaded).toEqual([]);
  expect(doc().querySelector(".acpmux-env-popover")).toBeNull();
});

test("Move to…: a Cloud chat lists This Mac and the other machines", async () => {
  const moved: string[] = [];
  await mount(true, {
    ...startedOn("cloud"),
    onOffload: () => undefined,
    moveTargets: [
      { id: "local", label: "", kind: "local" },
      { id: "vm-gpu", label: "gpu-box", kind: "cloud" },
    ],
    onMoveTo: (id: string) => moved.push(id),
  });
  await openPicker();
  // Under the machine card, the targets are the list itself (Continue on), with no Move to… step.
  expect(newRows().map(rowText)).toEqual([t("composer.thisMac"), "gpu-box"]);
  await act(async () => newRows()[0]!.click());
  expect(moved).toEqual(["local"]);
});

test("Move to…: a Cloud chat whose only target is This Mac keeps the Bring Back Local row it already names", async () => {
  await mount(true, {
    ...startedOn("cloud"),
    onOffload: () => undefined,
    moveTargets: [{ id: "local", label: "", kind: "local" }],
    onMoveTo: () => undefined,
  });
  await openPicker();
  expect(newRows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent)).toEqual([
    t("composer.bringBackLocal"),
  ]);
});

test("Move to…: a chat that started on a Cloud machine gets the row with no other move, and a refused target is greyed", async () => {
  const moved: string[] = [];
  await mount(true, {
    ...startedOn("cloud"),
    offloads: [],
    moveTargets: [
      { id: "vm-gpu", label: "gpu-box", kind: "cloud" },
      { id: "vm-old", label: "old-box", kind: "cloud", reason: "Update this machine first" },
    ],
    onMoveTo: (id: string) => moved.push(id),
  });
  await openPicker();
  // Under the machine card, the targets are the list itself (Continue on).
  expect(newRows().map(rowText)).toEqual(["gpu-box", expect.stringContaining("old-box")]);
  const refused = newRows()[1]!;
  expect(refused.querySelector(".acpmux-menu-description")?.textContent).toBe("Update this machine first");
  await act(async () => refused.click());
  expect(moved).toEqual([]);
  await act(async () => newRows()[0]!.click());
  expect(moved).toEqual(["vm-gpu"]);
});

test("a started Cloud chat's machine card shows its machine's load", async () => {
  const { setComposerSettings, DEFAULT_COMPOSER } = await import("../src/agent-session/acpmux/composerSettings");
  setComposerSettings(DEFAULT_COMPOSER);
  await mount(true, {
    ...startedOn("cloud"),
    onOffload: () => {},
    peerResources: { "build-cloud": { ramFreeGB: 8, coresBusy: 14, cores: 10, busy: true, lowMemory: false } },
    // acpmux's link to the machine is up: the card reads it as awake.
    peers: ["build-cloud"],
    peerKinds: { "build-cloud": "cloud" },
    peerConnected: { "build-cloud": true },
  });
  await openPicker();
  // The card says the load where the machine row's warning was (MachineCard.tsx).
  const values = [...doc().querySelectorAll(".acpmux-machine-card .acpmux-plan-usage-value")].map(
    (value) => value.textContent,
  );
  expect(values[0]).toBe(t("machineCard.loadValue", { load: "14", cores: "10" }));
});

test("Return on a search never moves a chat by itself", async () => {
  const { calls } = await mountStarted("local");
  await openPicker();
  await press(await typeKeys("cloud"), { key: "Enter" });
  expect(calls).toEqual([]);
});

test("a started chat with no move to offer keeps the fixed computer label", async () => {
  const fixed = () =>
    [...host.querySelectorAll(".acpmux-location-readonly")].some((label) =>
      (label.getAttribute("aria-label") ?? "").startsWith(t("composer.computer") + ":"),
    );
  // An SSH machine's chat has no move; the floating chat offers none (the host passes no onOffload);
  // a Cloud chat that no move from this Mac put there, or a chat the app won't move, gets none
  // from the app, whatever its machine's kind.
  const cases: [hostKind: "local" | "cloud" | "ssh", offload: boolean, offloads?: string[]][] = [
    ["ssh", true],
    ["local", false],
    ["cloud", true, []],
    ["local", true, []],
  ];
  for (const [hostKind, offload, offloads] of cases) {
    await mountStarted(hostKind, offload, offloads);
    expect(computerButton()).toBeUndefined();
    expect(fixed()).toBe(true);
    act(() => root?.unmount());
    root = undefined;
  }
});

test("Return on a machine search picks a matching machine, and runs nothing when none matches", async () => {
  let calls = await mount(true, longList);
  await openMachines();
  await press(await typeKeys("gpu"), { key: "Enter" });
  expect(calls).toEqual([["project", "/home/dev/model", "gpu-box"]]);
  act(() => root?.unmount());
  // "clou" names no machine: the machine list holds no Cloud action for Return to run.
  calls = await mount(true, {
    sessions: [],
    peers: [...boxes, "gpu-box", "lab"],
    peerKinds: Object.fromEntries([...boxes, "gpu-box", "lab"].map((name) => [name, "ssh"])),
  });
  await openMachines();
  const field = await typeKeys("clou");
  expect(labels()).toEqual([]);
  await press(field, { key: "Enter" });
  expect(calls).toEqual([]);
});

test("choosing the environment already chosen hands focus back to the prompt", async () => {
  const calls = await mount(true);
  await openPicker();
  await act(async () => machineRows()[0]!.click());
  expect(calls).toEqual([]);
  expect(doc().querySelector(".acpmux-env-popover")).toBeNull();
  expect(doc().activeElement).toBe(host.querySelector("textarea"));
});

test("⌥⌘1 on the environment already chosen stays the app's", async () => {
  const calls = await mount(true);
  const prompt = host.querySelector("textarea")!;
  prompt.focus();
  const event = new dom.window.KeyboardEvent("keydown", {
    bubbles: true,
    cancelable: true,
    key: "¡",
    code: "Digit1",
    altKey: true,
    metaKey: true,
  });
  await act(async () => {
    prompt.dispatchEvent(event);
  });
  expect(event.defaultPrevented).toBe(false);
  expect(calls).toEqual([]);
});

// A new chat makes a worktree from its folder menu. The bar above the composer holds the folder and
// the machine only (Leo 2026-10-31, on a New Worktree control there: "who put worktree on there").
const inFolder = {
  summary: {
    sessionId: "",
    harness: "claude",
    host: "This Mac",
    hostKind: "local",
    cwd: "/Users/you/src/cmux",
  },
};
const worktreeButton = () =>
  [...host.querySelectorAll<HTMLButtonElement>(".acpmux-location-button")].find(
    (button) => button.textContent?.trim() === t("worktree.new"),
  );
// New worktree from the current project's worktree list.
const newWorktreeFromMenu = async () => {
  const folder = host.querySelector<HTMLButtonElement>(
    `.acpmux-composer-context button[aria-label="${t("composer.folder")}"]`,
  );
  expect(folder, "no folder control").toBeTruthy();
  await act(async () => folder!.click());
  const expand = doc().querySelector<HTMLElement>("[data-current] .acpmux-location-worktrees");
  expect(expand, "no worktree list for the selected project").toBeTruthy();
  await act(async () => expand!.click());
  const action = [...doc().querySelectorAll<HTMLElement>("[data-worktree]")].find(
    (item) => item.textContent?.trim() === t("project.newWorktree"),
  );
  expect(action, "no New Worktree in the folder menu").toBeTruthy();
  await act(async () => action!.click());
};

test("previews on: New Worktree is in the folder menu, not a control beside the folder", async () => {
  const worktrees: string[] = [];
  await mount(true, { ...inFolder, onNewWorktree: (cwd: string) => worktrees.push(cwd) });
  expect(worktreeButton(), "a New Worktree control beside the folder").toBeUndefined();
  await newWorktreeFromMenu();
  expect(worktrees).toEqual(["/Users/you/src/cmux"]);
});

test("previews on: no New Worktree on another machine", async () => {
  await mount(true, { ...inFolder, onNewWorktree: () => undefined });
  const prompt = host.querySelector("textarea")!;
  prompt.focus();
  await press(prompt, { key: "™", code: "Digit2", altKey: true, metaKey: true });
  expect(worktreeButton()).toBeUndefined();
});

test("previews off: New Worktree stays in the folder menu only", async () => {
  await mount(false, { ...inFolder, onNewWorktree: () => undefined });
  expect(worktreeButton()).toBeUndefined();
});

async function mountNewTab(onNewWorktree: (cwd: string) => Promise<string | undefined>, snapshot = noChat()) {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  const noop = () => {};
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <NewTabScreen
        snapshot={snapshot}
        lastAgent="claude"
        cwd="/Users/you/src/app"
        startCwd="/Users/you/src/app"
        environments
        onConnect={noop}
        onNewWorktree={onNewWorktree}
        onAsk={noop}
        onOpen={noop}
        onSearch={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
}

const folderName = () =>
  host.querySelector<HTMLButtonElement>(`.acpmux-composer-context button[aria-label="${t("composer.folder")}"]`)
    ?.textContent ?? "";

test("New Tab, previews on: New Worktree starts the chat in the worktree the host made", async () => {
  const asked: string[] = [];
  await mountNewTab(async (cwd) => {
    asked.push(cwd);
    return "/Users/you/wt/app-blue-fox";
  });
  expect(folderName()).toBe("app");
  await newWorktreeFromMenu();
  expect(asked).toEqual(["/Users/you/src/app"]);
  expect(folderName()).toContain("fox");
});

test("New Tab, previews on: a refused worktree says so above the card, and the folder stays", async () => {
  await mountNewTab(async () => {
    throw new Error("not a git repository");
  });
  await newWorktreeFromMenu();
  // Said plainly; the host's own words (git's) go to the log (Leo, 2026-11-12: "we want good error
  // states. We don't want busted errors.").
  expect(host.querySelector('[role="alert"]')?.textContent).toBe(t("worktree.failedPlain"));
  expect(host.textContent).not.toContain("not a git repository");
  // Retry asks for the same folder's worktree again.
  expect(
    [...host.querySelectorAll<HTMLButtonElement>(".acpmux-folder-choice-button")].some(
      (button) => button.textContent === t("project.retry"),
    ),
  ).toBe(true);
  expect(folderName()).toBe("app");
});

test("New Tab, previews on: a slower worktree reply doesn't replace a newer choice", async () => {
  const replies: ((folder: string) => void)[] = [];
  await mountNewTab(() => new Promise<string | undefined>((resolve) => replies.push(resolve)));
  await newWorktreeFromMenu();
  await newWorktreeFromMenu();
  await act(async () => replies[1]!("/Users/you/wt/app-blue-fox"));
  await act(async () => replies[0]!("/Users/you/wt/app-red-owl"));
  expect(folderName()).toContain("fox");
});

test("New Tab, previews on: a worktree reply after a machine pick doesn't take the chat back here", async () => {
  const replies: ((folder: string) => void)[] = [];
  const snapshot = noChat([], {
    peers: ["devbox"],
    peerKinds: { devbox: "ssh" },
    peerConnected: { devbox: true },
  });
  await mountNewTab(() => new Promise<string | undefined>((resolve) => replies.push(resolve)), snapshot);
  await newWorktreeFromMenu();
  await openMachines();
  const devbox = machineRows().find((row) => row.textContent?.includes("devbox"))!;
  await act(async () => devbox.click());
  await act(async () => replies[0]!("/Users/you/wt/app-red-owl"));
  expect(computerButton()?.getAttribute("aria-label")).toBe(
    `${t("composer.computer")}: ${t("composer.otherDevices")} · devbox`,
  );
  expect(folderName()).not.toContain("owl");
});

test("Cloud picked: the chip and the menu's Cloud row say only Cloud for every team (https://github.com/manaflow-ai/cmux/issues/45695)", async () => {
  const cloud = await import("../src/agent-session/acpmux/cloudMachines");
  for (const stripLayout of ["combined", "where-machine"] as const)
    for (const team of [
      { name: "Austin Wang's Team", personal: false },
      { name: "Personal", personal: true },
    ]) {
      // The app's reply names the active team; nothing in the composer draws it.
      cloud.setCloudTeamForTest(team);
      await mount(true, {
        stripLayout,
        cloudSignedIn: true,
        runMode: { mode: "cloud", onMode: () => undefined },
      });
      const chip = computerButton()!;
      expect(chip.querySelector(".acpmux-team-tag")).toBeNull();
      expect(chip.querySelector(".acpmux-location-label")?.textContent).toBe(t("composer.cloud"));
      expect(chip.getAttribute("aria-label")).not.toContain(team.name);
      await openPicker();
      const row = doc().querySelector('.acpmux-env-popover [data-mode="cloud"]');
      expect(row).not.toBeNull();
      expect(row!.querySelector(".acpmux-team-tag")).toBeNull();
      expect(row!.querySelector(".acpmux-menu-label")?.textContent).toBe(t("composer.cloud"));
      expect(row!.textContent).not.toContain(team.name);
      act(() => root?.unmount());
      root = undefined;
    }
  cloud.setCloudTeamForTest(undefined);
});

test("without Labs, or once the chat started, there is no Sandboxed", async () => {
  const runMode = { mode: "persistent", onMode: () => undefined };
  await mount(false, { runMode });
  expect(host.textContent).not.toContain(t("composer.sandboxed"));
  act(() => root?.unmount());
  root = undefined;
  await mount(true, { runMode, started: true, onOffload: () => undefined, offloads: ["move"] });
  await openPicker();
  await press(doc().body, { key: "Alt", altKey: true });
  expect(doc().querySelector('.acpmux-env-popover [data-mode="sandboxed"]')).toBeNull();
});

// The daemon's host list (`_acpmux/status` peers as the relay keeps them, sorted by name): four
// machines of the person's own, two numbered VM pools (some still reconnecting) and a Cloud machine.
const pools = [
  ...Array.from({ length: 6 }, (_, index) => ({
    name: `agent-vm-${index + 1}`,
    state: index >= 2 ? (index === 5 ? "degraded" : "reconnecting") : "connected",
  })),
  ...Array.from({ length: 10 }, (_, index) => ({
    name: `ci-vm-${String(index + 1).padStart(2, "0")}`,
    state: "connected",
  })),
];
const daemonHosts = {
  peers: [
    ...[
      ...pools,
      { name: "build-mini-2", state: "connected" },
      { name: "desk-mac", state: "connected" },
      { name: "gpu-box", state: "offline" },
      { name: "home-linux", state: "connected" },
    ].map(({ name, state }) => ({
      name,
      transport: "ssh",
      connected: state !== "reconnecting" && state !== "offline",
      state,
    })),
    { name: "cloud-1", transport: "wss", connected: true, state: "connected" },
  ].sort((a, b) => (a.name < b.name ? -1 : 1)),
};

async function daemonMachines() {
  const environments = await import("../src/agent-session/acpmux/environments");
  const machines = environments.knownMachines(
    daemonHosts.peers.map((peer) => peer.name),
    [],
    environments.peerKindsFromStatus(daemonHosts),
    [],
    environments.peerConnectedFromStatus(daemonHosts),
    environments.peerStatesFromStatus(daemonHosts),
  );
  return { ...environments, machines };
}

test("the daemon's host list maps to sections, connected first, in number order, each with its state", async () => {
  const { machines, orderEnvironments, environmentSections, environmentReady, numberedEnvironments } =
    await daemonMachines();
  expect(machines).toHaveLength(21);
  const sections = environmentSections(machines);
  const ordered = orderEnvironments(machines);
  expect(ordered.map((machine) => [machine.label, sections.get(machine.id), machine.state])).toEqual([
    // The person's own: SSH machines that are no numbered pool (one numbered name alone is not).
    ["build-mini-2", "mine", "connected"],
    ["desk-mac", "mine", "connected"],
    ["home-linux", "mine", "connected"],
    ["gpu-box", "mine", "offline"],
    // Cloud and VMs: the pools by number (2 before 10) and the Cloud machine, then the rest.
    ["agent-vm-1", "fleet", "connected"],
    ["agent-vm-2", "fleet", "connected"],
    ...Array.from({ length: 10 }, (_, index) => [`ci-vm-${String(index + 1).padStart(2, "0")}`, "fleet", "connected"]),
    ["cloud-1", "fleet", "connected"],
    ["agent-vm-3", "fleet", "reconnecting"],
    ["agent-vm-4", "fleet", "reconnecting"],
    ["agent-vm-5", "fleet", "reconnecting"],
    // Connected but still in its handshake: not a place a chat starts yet.
    ["agent-vm-6", "fleet", "degraded"],
  ]);
  expect(ordered.filter((machine) => !environmentReady(machine))).toHaveLength(5);
  const numbered = numberedEnvironments(machines).map((machine) => machine.label);
  expect(numbered.join(" ")).toBe(
    "build-mini-2 desk-mac home-linux agent-vm-1 agent-vm-2 ci-vm-01 ci-vm-02 ci-vm-03 ci-vm-04",
  );
});

test("a peer's link state reads the same from the relayed reply and the daemon's own; an older daemon's none", async () => {
  const { peerStatesFromStatus, environmentReady } = await import("../src/agent-session/acpmux/environments");
  expect(peerStatesFromStatus({ peers: [{ name: "a", url: "ssh://a", state: "reconnecting" }] })).toEqual({
    a: "reconnecting",
  });
  expect(
    peerStatesFromStatus({
      peers: [{ name: "a", transport: "ssh", state: "connected" }, { name: "b" }],
    }),
  ).toEqual({ a: "connected" });
  // No state: the connected flag decides; nothing known counts as a place to start.
  expect(environmentReady({ id: "a", label: "a", kind: "ssh", connected: false })).toBe(false);
  expect(environmentReady({ id: "a", label: "a", kind: "ssh" })).toBe(true);
});

const daemonProps = async (extra: Record<string, unknown> = {}) => {
  const { peerKindsFromStatus, peerConnectedFromStatus, peerStatesFromStatus } =
    await import("../src/agent-session/acpmux/environments");
  const computers: string[] = [];
  return {
    computers,
    props: {
      sessions: [],
      peers: daemonHosts.peers.map((peer) => peer.name),
      peerKinds: peerKindsFromStatus(daemonHosts),
      peerConnected: peerConnectedFromStatus(daemonHosts),
      peerStates: peerStatesFromStatus(daemonHosts),
      onComputer: (computer: string) => computers.push(computer),
      ...extra,
    },
  };
};

test("previews on: every machine the daemon lists, grouped; the ones not connected greyed with their state", async () => {
  const { computers, props } = await daemonProps();
  await mount(true, props);
  await openMachines();
  // The four machines acpmux cannot reach wait under Unavailable (4); opened, they end the list.
  expect(machineRows()).toHaveLength(18);
  expect(unavailableRow()?.textContent).toBe(t("composer.envUnavailableGroup", { n: 4 }));
  await openUnavailable();
  const shown = machineRows();
  expect(shown).toHaveLength(22);
  // No section headers and no hairline: one list of machines.
  expect(rows().filter((row) => row.querySelector("[data-divider], [data-section]"))).toHaveLength(0);
  const greyed = shown.filter((row) => row.querySelector('.acpmux-env-row[data-ready="false"]'));
  expect(
    greyed.map((row) => [
      row.querySelector(".acpmux-menu-label")?.textContent,
      row.querySelector(".acpmux-env-state")?.textContent,
    ]),
  ).toEqual([
    // agent-vm-6, still in its handshake, draws as ready: no greying, no Connecting word (#55968).
    ["gpu-box", t("composer.envNotConnected")],
    ["agent-vm-3", t("header.reconnecting")],
    ["agent-vm-4", t("header.reconnecting")],
    ["agent-vm-5", t("header.reconnecting")],
  ]);
  // A greyed machine is no pick: the list stays open.
  const label = (row: Element) => row.querySelector(".acpmux-menu-label")?.textContent;
  expect(shown.slice(1, 4).map(label).join(" ")).toBe("build-mini-2 desk-mac home-linux");
  expect(shown.slice(-4).map(label).join(" ")).toBe("gpu-box agent-vm-3 agent-vm-4 agent-vm-5");
  expect(greyed.every((row) => row.querySelector('[aria-disabled="true"]'))).toBe(true);
  await act(async () => greyed[0]!.click());
  expect(computers).toEqual([]);
  expect(doc().querySelector(".acpmux-env-popover")).not.toBeNull();
  // A connected one is: the new chat moves there.
  const target = shown.find((row) => label(row) === "ci-vm-10")!;
  await act(async () => target.click());
  expect(computers).toEqual(["ci-vm-10"]);
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: ci-vm-10`);
});

test("previews on: 20+ machines stay searchable by name and section", async () => {
  const { props } = await daemonProps();
  await mount(true, props);
  await openMachines();
  await type("agent 1");
  expect(machineRows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent)).toEqual(["agent-vm-1"]);
  await type("my machines");
  const mine = machineRows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent);
  expect(mine.join(" ")).toBe("build-mini-2 desk-mac home-linux gpu-box");
});

test("previews off: the plain Computer menu lists the same machines, in the same sections, greyed the same way", async () => {
  const { computers, props } = await daemonProps();
  await mount(false, props);
  await openPicker();
  // The machine rows (SSH… and New Cloud Machine follow them as buttons).
  const items = [...doc().querySelectorAll<HTMLElement>(".acpmux-location-menu .acpmux-menu-item")].filter((item) =>
    item.querySelector(".acpmux-location-name"),
  );
  const names = items.map((item) => item.querySelector(".acpmux-menu-label")?.textContent);
  expect(names.slice(0, 5)).toEqual(["cosmic-gray", "build-mini-2", "desk-mac", "home-linux", "gpu-box"]);
  expect(names).toHaveLength(22);
  expect(
    items.map((item) => item.querySelector(".acpmux-location-name")!.getAttribute("data-section")).filter(Boolean),
  ).toEqual([t("composer.thisMac"), t("composer.envMine"), t("composer.envFleet")]);
  const offline = items[4]!;
  expect(offline.querySelector(".acpmux-location-name")!.getAttribute("data-ready")).toBe("false");
  expect(offline.querySelector(".acpmux-menu-description")?.textContent).toBe(t("composer.envNotConnected"));
  await act(async () => offline.click());
  expect(computers).toEqual([]);
  expect(doc().querySelector(".acpmux-location-menu")).not.toBeNull();
  await act(async () => items[2]!.click());
  expect(computers).toEqual(["desk-mac"]);
});

test("the plain Computer menu warns when a remote machine reaches its CPU budget", async () => {
  await mount(false, {
    peerResources: {
      "gpu-box": { ramFreeGB: 8, coresBusy: 14, cores: 10, busy: true, lowMemory: false },
    },
  });
  await openPicker();
  const row = [...doc().querySelectorAll<HTMLElement>(".acpmux-location-menu .acpmux-menu-item")].find(
    (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
  )!;
  expect(row.querySelector(".acpmux-location-name")?.getAttribute("data-warning")).toBe("true");
  expect(row.querySelector(".acpmux-menu-description")?.textContent).toBe(
    t("composer.machineHighLoad", { busy: 14, cores: 10 }),
  );
});

test("the plain Computer menu warns with free memory when CPU is fine", async () => {
  await mount(false, {
    peerResources: {
      "gpu-box": { ramFreeGB: 1.2, coresBusy: 2, cores: 10, busy: false, lowMemory: true },
    },
  });
  await openPicker();
  const row = [...doc().querySelectorAll<HTMLElement>(".acpmux-location-menu .acpmux-menu-item")].find(
    (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
  )!;
  expect(row.querySelector(".acpmux-location-name")?.getAttribute("data-warning")).toBe("true");
  expect(row.querySelector(".acpmux-menu-description")?.textContent).toBe(
    t("composer.machineLowMemory", { free: "1.2" }),
  );
});

test("a healthy machine stays quiet and the warning setting can hide a warning", async () => {
  await mount(false, {
    peerResources: {
      "gpu-box": { ramFreeGB: 8, coresBusy: 2, cores: 10, busy: false, lowMemory: false },
    },
  });
  await openPicker();
  let row = [...doc().querySelectorAll<HTMLElement>(".acpmux-location-menu .acpmux-menu-item")].find(
    (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
  )!;
  expect(row.querySelector(".acpmux-location-name")?.getAttribute("data-warning")).toBeNull();
  expect(row.querySelector(".acpmux-menu-description")).toBeNull();

  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  await mount(false, {
    showMachineLoadWarnings: false,
    peerResources: {
      "gpu-box": { ramFreeGB: 1.2, coresBusy: 14, cores: 10, busy: true, lowMemory: true },
    },
  });
  await openPicker();
  row = [...doc().querySelectorAll<HTMLElement>(".acpmux-location-menu .acpmux-menu-item")].find(
    (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
  )!;
  expect(row.querySelector(".acpmux-location-name")?.getAttribute("data-warning")).toBeNull();
  expect(row.querySelector(".acpmux-menu-description")).toBeNull();
});

test("a warning is withheld while a machine is not ready", async () => {
  await mount(false, {
    peerConnected: { "gpu-box": false },
    peerResources: {
      "gpu-box": { ramFreeGB: 1.2, coresBusy: 14, cores: 10, busy: true, lowMemory: true },
    },
  });
  await openPicker();
  const row = [...doc().querySelectorAll<HTMLElement>(".acpmux-location-menu .acpmux-menu-item")].find(
    (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
  )!;
  expect(row.querySelector(".acpmux-location-name")?.getAttribute("data-warning")).toBeNull();
  expect(row.querySelector(".acpmux-menu-description")?.textContent).toBe(t("composer.envNotConnected"));
});

test("turning the warning setting off updates an already-open menu", async () => {
  const { setComposerSettings, DEFAULT_COMPOSER } = await import("../src/agent-session/acpmux/composerSettings");
  setComposerSettings(DEFAULT_COMPOSER);
  await mount(false, {
    peerResources: {
      "gpu-box": { ramFreeGB: 1.2, coresBusy: 14, cores: 10, busy: true, lowMemory: true },
    },
  });
  await openPicker();
  const row = () =>
    [...doc().querySelectorAll<HTMLElement>(".acpmux-location-menu .acpmux-menu-item")].find(
      (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
    )!;
  expect(row().querySelector(".acpmux-location-name")?.getAttribute("data-warning")).toBe("true");
  await act(async () => setComposerSettings({ showMachineLoadWarnings: false }));
  expect(row().querySelector(".acpmux-location-name")?.getAttribute("data-warning")).toBeNull();
  expect(row().querySelector(".acpmux-menu-description")).toBeNull();
  setComposerSettings(DEFAULT_COMPOSER);
});

test("the environment picker warns on a ready machine at its CPU budget, as the plain menu does", async () => {
  const { setComposerSettings, DEFAULT_COMPOSER } = await import("../src/agent-session/acpmux/composerSettings");
  setComposerSettings(DEFAULT_COMPOSER);
  await mount(true, {
    peerResources: {
      "gpu-box": { ramFreeGB: 8, coresBusy: 14, cores: 10, busy: true, lowMemory: false },
    },
  });
  await openMachines();
  const row = () =>
    [...doc().querySelectorAll<HTMLElement>(".acpmux-env-popover .acpmux-env-row")].find(
      (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
    )!;
  const warning = row().querySelector('.acpmux-env-state[data-warning="true"]');
  expect(warning?.textContent).toBe(t("composer.machineHighLoad", { busy: 14, cores: 10 }));
  await act(async () => setComposerSettings({ showMachineLoadWarnings: false }));
  expect(row().querySelector('.acpmux-env-state[data-warning="true"]')).toBeNull();
  setComposerSettings(DEFAULT_COMPOSER);
});

test("the environment picker withholds a warning while a machine is not ready", async () => {
  await mount(true, {
    peerConnected: { "gpu-box": false },
    peerResources: {
      "gpu-box": { ramFreeGB: 1.2, coresBusy: 14, cores: 10, busy: true, lowMemory: true },
    },
  });
  await openMachines();
  await openUnavailable();
  const row = [...doc().querySelectorAll<HTMLElement>(".acpmux-env-popover .acpmux-env-row")].find(
    (item) => item.querySelector(".acpmux-menu-label")?.textContent === "gpu-box",
  )!;
  expect(row.querySelector('.acpmux-env-state[data-warning="true"]')).toBeNull();
});

test("an open machine list reads the machines again until it closes", async () => {
  const { MACHINES_REFRESH_MS } = await import("../src/agent-session/acpmux/environmentPickerModel");
  expect(MACHINES_REFRESH_MS).toBeLessThanOrEqual(5_000);
  const { props } = await daemonProps();
  const realSetInterval = globalThis.setInterval;
  const realClearInterval = globalThis.clearInterval;
  // Only the machine list's own timer (its period) is counted; anything else runs as it would.
  const timers = new Map<unknown, () => void>();
  globalThis.setInterval = ((callback: () => void, ms?: number, ...rest: unknown[]) => {
    const id = realSetInterval(callback, ms, ...rest);
    if (ms === MACHINES_REFRESH_MS) timers.set(id, callback);
    return id;
  }) as unknown as typeof setInterval;
  globalThis.clearInterval = ((id: Parameters<typeof clearInterval>[0]) => {
    timers.delete(id);
    realClearInterval(id);
  }) as unknown as typeof clearInterval;
  try {
    await mount(true, props);
    await openPicker();
    expect(refreshes).toBe(1);
    expect(timers.size).toBe(1);
    await act(async () => {
      for (const tick of timers.values()) tick();
    });
    expect(refreshes).toBe(2);
    await press(doc().querySelector(".acpmux-env-popover input")!, { key: "Escape" });
    expect(doc().querySelector(".acpmux-env-popover")).toBeNull();
    expect(timers.size).toBe(0);
  } finally {
    globalThis.setInterval = realSetInterval;
    globalThis.clearInterval = realClearInterval;
  }
});

test("a numbered pair is the person's own; three or more of one stem are a pool", async () => {
  const { environmentSections } = await import("../src/agent-session/acpmux/environments");
  const ssh = (name: string) => ({
    id: name,
    label: name,
    kind: "ssh" as const,
    connected: true,
    state: "connected",
  });
  const sections = environmentSections(
    ["build-mini-1", "build-mini-2", "cmux16", "lane-1", "lane-2", "lane-3"].map(ssh),
  );
  expect(Object.fromEntries(sections)).toEqual({
    "build-mini-1": "mine",
    "build-mini-2": "mine",
    cmux16: "mine",
    "lane-1": "fleet",
    "lane-2": "fleet",
    "lane-3": "fleet",
  });
});

test("a chat's machine the daemon no longer lists is shown not connected, and is no pick", async () => {
  const { knownMachines, environmentReady } = await import("../src/agent-session/acpmux/environments");
  const machines = knownMachines(
    ["listed"],
    [
      { peer: "removed", host: "removed" },
      { peer: "listed", host: "listed" },
    ],
    { listed: "ssh" },
    [],
    { listed: true },
    { listed: "connected" },
  );
  expect(machines.map((machine) => [machine.id, machine.connected, environmentReady(machine)])).toEqual([
    ["listed", true, true],
    ["removed", false, false],
  ]);
});

test("Labs: Sandboxed is Cloud's other face, shown while ⌥ is held or searched, never a row of its own", async () => {
  const calls: unknown[][] = [];
  const runMode = { mode: "persistent", onMode: (mode: string) => calls.push(["mode", mode]) };
  await mount(true, { runMode });
  await openPicker();
  const before = rows().length;
  expect(doc().querySelector('.acpmux-env-popover [data-mode="sandboxed"]')).toBeNull();
  await press(doc().body, { key: "Alt", altKey: true });
  expect(rows()).toHaveLength(before);
  const sandbox = rows().find((row) => row.querySelector('[data-mode="sandboxed"]'))!;
  expect(rowText(sandbox)).toContain(t("composer.sandboxed"));
  await act(async () => sandbox.click());
  expect(calls).toEqual([["mode", "sandboxed"]]);
  // ⌥ already held as the control is pressed shows it too.
  await openPicker({ altKey: true });
  expect(doc().querySelector('.acpmux-env-popover [data-mode="sandboxed"]')).toBeTruthy();
});

test("Labs: with Sandboxed picked the control names it, no machine is checked, and a machine pick goes back to Persistent", async () => {
  const calls: unknown[][] = [];
  const runMode = { mode: "sandboxed", onMode: (mode: string) => calls.push(["mode", mode]) };
  const picks = await mount(true, { runMode });
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: ${t("composer.sandboxed")}`);
  await openPicker();
  expect(doc().querySelector('.acpmux-env-popover [data-mode="sandboxed"][data-current]')).toBeTruthy();
  expect(machineRows().some((row) => row.querySelector("[data-current]"))).toBe(false);
  await press(doc().querySelector(".acpmux-env-popover input")!, { key: "Escape" });
  await openMachines();
  expect(machineRows().some((row) => row.querySelector("[data-current]"))).toBe(false);
  await act(async () => machineRows()[1]!.click());
  expect(calls).toEqual([["mode", "persistent"]]);
  expect(picks.at(-1)?.[0]).toBe("project");
  // ⌥ shows Cloud again while Sandboxed is the pick; picking it makes Cloud where the chat runs.
  calls.length = 0;
  await openPicker();
  await press(doc().body, { key: "Alt", altKey: true });
  expect(doc().querySelector('.acpmux-env-popover [data-mode="sandboxed"]')).toBeNull();
  const cloud = rows().find((row) => row.querySelector('.acpmux-env-row[data-mode="cloud"]'))!;
  await act(async () => cloud.click());
  expect(calls).toEqual([["mode", "cloud"]]);
});

// Leo, 2026-10-31, on the picker's menu (Search environments, an Auto row, This Mac, Cloud and VMs
// and New environment headers, Cloud's long second line, New Cloud Machine…, Open Cloud…, Create
// environment): "bro this text is so stupid why is there so much nonsense just a
// little cloud icon or the selection you know whatever works just not the existing
// GAHHH". Then: "we ideally also can just hide the machines too and it's just a cloud button without
// as much of the whole subttitling on whatever... it's just a cloud button". Then, 2026-11-03, on
// Codex desktop's strip: "imo claude has kinda bad ways to deal with remote stuff. chatgpt's is
// better." / "yeah chatgpt codex has nicer ways to deal with stuff" / "and you can also just start
// with nothing". A new chat's strip is three single-purpose chips: Project | Where (This Mac, Cloud,
// Other devices; one line each, no headers) | Machine, only while the pick is another machine. The
// setup actions live on the Where control's right-click menu. Austin, 2026-11-12: Where's third row
// is Other devices, with the count of the person's machines a chat can start on and a chevron; it
// opens those machines in the Where menu itself (it was Remote, which opened the machine chip).
const labels = () => rows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent ?? "");
const alone = { sessions: [], peers: [], peerKinds: {}, peerConnected: {} };

// The shipped strip heads a new chat, which always has Run as (`runMode`): its Cloud row is where the chat
// runs (cmux#47677: with no new chat there is no Cloud row at all).
const shipped = { stripLayout: "where-machine", runMode: { mode: "persistent", onMode: () => undefined } };
const noNewChat = { stripLayout: "where-machine" };
const chipButton = (name: string) =>
  [...host.querySelectorAll<HTMLButtonElement>(".acpmux-location-button")].find((button) =>
    (button.getAttribute("aria-label") ?? "").startsWith(name + ":"),
  );
const machineButton = () => chipButton(t("composer.machine"));
const popoverRows = (kind: string) => [
  ...doc().querySelectorAll<HTMLElement>(
    `.acpmux-env-popover.acpmux-env-rows-${kind}:not([data-closed]) .acpmux-menu-item`,
  ),
];
const popoverLabels = (kind: string) =>
  popoverRows(kind).map((row) => row.querySelector(".acpmux-menu-label")?.textContent ?? "");
const whereLabels = [t("composer.thisMac"), t("composer.cloud"), t("composer.otherDevices")];
/// Other devices' rows, in its list open to the side of Where (Leo 2026-12-10: "i think it should just open up to
/// the side of this?").
const deviceRows = () => [
  ...doc().querySelectorAll<HTMLElement>(
    ".acpmux-env-side.acpmux-env-devices:not(.acpmux-env-agents):not([data-closed]) .acpmux-menu-item",
  ),
];
const deviceLabels = () => deviceRows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent ?? "");
/// Where > Other devices: the person's own machines, beside the Where menu.
async function openDevices() {
  await openPicker();
  const devices = popoverRows("where").find((row) => row.querySelector('[data-action="otherDevices"]'));
  expect(devices, "no Other devices row").toBeTruthy();
  await act(async () => devices!.click());
  expect(doc().querySelector(".acpmux-env-popover.acpmux-env-devices"), "Other devices did not open").not.toBeNull();
}
/// Picks one of them, as the machine chip's pick.
async function pickDevice(name: string) {
  await openDevices();
  const row = deviceRows().find((candidate) => candidate.querySelector(".acpmux-menu-label")?.textContent === name);
  expect(row, `no ${name} row`).toBeTruthy();
  await act(async () => row!.click());
}

test("Leo's menu: Where is This Mac, Cloud and Other devices, however many machines there are", async () => {
  await mount(true, { ...shipped, ...alone });
  await openPicker();
  expect(labels()).toEqual(whereLabels);
  act(() => root?.unmount());
  await mount(true, shipped);
  await openPicker();
  expect(labels()).toEqual(whereLabels);
  // No hairline and no machine name on any row; This Mac keeps ⌥⌘1, Cloud and Other devices are no machine.
  expect(rows().filter((row) => row.querySelector("[data-divider]"))).toHaveLength(0);
  expect(rows().map((row) => row.querySelector(".acpmux-env-key")?.textContent)).toEqual(["⌥⌘1", undefined, undefined]);
  const text = doc().querySelector(".acpmux-env-popover")!.textContent ?? "";
  for (const name of ["gpu-box", "build-cloud", "cloud-1"]) expect(text, name).not.toContain(name);
});

test("Leo's menu: Cloud picks a new machine for the new chat, never one of the listed machines", async () => {
  // With Run as: Cloud is the chat's mode, and the host's cloud.startChat gives the workspace its own
  // new machine (cmux-tui, one workspace per machine, #30020); the page names no machine.
  const modes: unknown[][] = [];
  const calls = await mount(true, {
    ...shipped,
    runMode: { mode: "persistent", onMode: (mode: string) => modes.push(["mode", mode]) },
  });
  await openPicker();
  const cloud = rows().find((row) => row.querySelector('.acpmux-env-row[data-mode="cloud"]'))!;
  expect(cloud.querySelector(".acpmux-menu-label")?.textContent).toBe(t("composer.cloud"));
  await act(async () => cloud.click());
  expect(modes).toEqual([["mode", "cloud"]]);
  expect(calls).toEqual([]);
  act(() => root?.unmount());
  // Without Run as there is no new chat to point at Cloud: no Cloud row, and nothing makes a machine
  // (cmux#47677; New Cloud Machine… stays on the right-click menu).
  const connects = await mount(true, noNewChat);
  await openPicker();
  expect(rows().some((row) => row.querySelector('.acpmux-env-row[data-mode="cloud"]'))).toBe(false);
  expect(connects).toEqual([]);
});

test("three pickers: Other devices counts and opens the person's machines and Cloud machines in place; a pick is Where's", async () => {
  const calls = await mount(true, shipped);
  expect(machineButton()).toBeUndefined();
  await openPicker();
  const devices = popoverRows("where").find((row) => row.querySelector('[data-action="otherDevices"]'))!;
  // gpu-box is the person's one ready device: Cloud machines are counted only when there are none of those
  // (Austin, 2026-12-07: "these are not my other devices these are all the cloud machines").
  expect(devices.querySelector(".acpmux-env-count")?.textContent).toBe("1");
  expect(devices.querySelector(".acpmux-env-more-chevron")).not.toBeNull();
  await act(async () => devices.click());
  // Opening picks nothing: the list is the person's own machines, Cloud ones included, ready first,
  // Add Machine… last; no This Mac, no Cloud row, no section.
  expect(calls).toEqual([]);
  expect(machineButton()).toBeUndefined();
  // It opens to the side: Where keeps its rows, with Other devices marked open (Leo 2026-12-10: "it shuoldn't
  // stretch the base menu after opening").
  expect(popoverLabels("where")).toEqual(whereLabels);
  expect(devices.querySelector("[data-action='otherDevices'][data-expanded]")).not.toBeNull();
  // The person's own machines first, then Cloud machines (build-cloud) under their own heading; the long-down one
  // under Unavailable (Austin, 2026-12-07: "potentially we want another category for this").
  expect(deviceLabels()).toEqual([
    "gpu-box",
    "build-cloud",
    t("composer.envUnavailableGroup", { n: 1 }),
    t("composer.addMachine"),
  ]);
  expect(
    [...doc().querySelectorAll(".acpmux-env-popover.acpmux-env-devices [data-section]")].map((row) =>
      row.getAttribute("data-section"),
    ),
  ).toEqual([t("composer.yourDevices"), t("composer.cloudMachines")]);
  await act(async () =>
    deviceRows()
      .find((row) => row.textContent?.startsWith("gpu-box"))!
      .click(),
  );
  expect(calls).toEqual([["project", "/home/dev/model", "gpu-box"]]);
  // No third machine chip: Where's own face names the machine.
  expect(machineButton()).toBeUndefined();
  expect(computerButton()?.querySelector(".acpmux-location-label")?.textContent).toBe("gpu-box");
  // Its accessible name says Other devices, and the menu checks it.
  expect(computerButton()?.getAttribute("aria-label")).toBe(
    `${t("composer.computer")}: ${t("composer.otherDevices")} · gpu-box`,
  );
  await openPicker();
  const checked = popoverRows("where").map((row) => row.querySelector(".acpmux-env-row")!.hasAttribute("data-current"));
  expect(checked).toEqual([false, false, true]);
});

test("Leo's menu: Escape in Other devices closes the menu, as Move to… does", async () => {
  await mount(true, shipped);
  await openDevices();
  await press(doc().querySelector(".acpmux-env-popover.acpmux-env-devices input")!, { key: "Escape" });
  expect(doc().querySelector(".acpmux-env-popover:not([data-closed])")).toBeNull();
  // Opened again, it is the Where list.
  await openPicker();
  expect(popoverLabels("where")).toEqual(whereLabels);
});

test("Leo's menu: no section headers, no second lines, and no setup rows", async () => {
  await mount(true, { ...shipped, runMode: { mode: "persistent", onMode: () => undefined } });
  await openPicker();
  const popover = doc().querySelector<HTMLElement>(".acpmux-env-popover")!;
  expect(popover.querySelectorAll("[data-section], [data-first-section]")).toHaveLength(0);
  expect(popover.querySelectorAll(".acpmux-env-detail")).toHaveLength(0);
  // A row's text is its one label: no line under it.
  for (const row of rows()) expect(row.querySelectorAll(".acpmux-menu-text > *"), rowText(row)).toHaveLength(1);
  const text = popover.textContent ?? "";
  for (const key of [
    "composer.newCloudMachine",
    "composer.newCloudMachineDetail",
    "composer.openCloud",
    "composer.connectSSH",
    "composer.connectPhone",
    "composer.addMachine",
    "composer.newEnvironment",
    "composer.envMine",
    "composer.envFleet",
    "environment.create",
  ] as const)
    expect(text, key).not.toContain(t(key));
  expect(text).not.toContain("Auto ·");
});

test("Leo's menu: the Where list never searches; Machines… searches only from eight machines", async () => {
  const { ENVIRONMENT_SEARCH_MIN } = await import("../src/agent-session/acpmux/environmentPickerModel");
  expect(ENVIRONMENT_SEARCH_MIN).toBe(8);
  await mount(true, shipped);
  await openMachines();
  const popover = () => doc().querySelector<HTMLElement>(".acpmux-env-popover")!;
  expect(popover().classList.contains("acpmux-env-searchless")).toBe(true);
  expect(popover().querySelector("input")!.getAttribute("placeholder")).toBeNull();
  // Keys typed into a list with no field filter nothing.
  await type("gpu");
  expect(labels()).toHaveLength(4);
  act(() => root?.unmount());
  const many = Array.from({ length: 8 }, (_, index) => `box-${index + 1}`);
  await mount(true, { ...shipped, peers: many, peerKinds: Object.fromEntries(many.map((name) => [name, "ssh"])) });
  await openPicker();
  expect(popover().classList.contains("acpmux-env-searchless")).toBe(true);
  await press(popover().querySelector("input")!, { key: "Escape" });
  await openMachines();
  expect(popover().classList.contains("acpmux-env-searchless")).toBe(false);
  // Machines, not environments (Austin, 2026-12-07); a list holding saved environments still says environments.
  expect(popover().querySelector("input")!.getAttribute("placeholder")).toBe(t("composer.machineSearch"));
  await type("box-3");
  expect(labels()).toEqual(["box-3"]);
});

test("Leo's menu: the setup actions are the Where control's right-click menu, each running its host action", async () => {
  const calls = await mount(true, shipped);
  const items = () => [...doc().querySelectorAll<HTMLElement>('[role="menu"] [role="menuitem"]')];
  const rightClick = async () =>
    act(async () =>
      computerButton()!.dispatchEvent(
        new dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 10, clientY: 10 }),
      ),
    );
  await rightClick();
  expect(items().map((item) => item.textContent)).toEqual([
    t("composer.machinesList"),
    t("composer.newCloudMachine"),
    t("composer.openCloud"),
    t("composer.connectSSH"),
    t("composer.addMachine"),
    t("composer.connectPhone"),
  ]);
  for (const index of [1, 2, 3, 4, 5]) {
    if (index > 1) await rightClick();
    await act(async () => items()[index]!.click());
  }
  expect(calls).toEqual([
    ["connect", "cloud"],
    ["connect", "cloudPage"],
    ["connect", "ssh"],
    ["connect", "addMachine"],
    ["connect", "phone"],
  ]);
});

test("Leo's menu: the moved actions keep their homes in the app (palette, File menu, Settings, Cloud page)", async () => {
  const { readFileSync } = await import("node:fs");
  const { CONNECT_ACTIONS } = await import("../src/agent-session/acpmux/environments");
  // The app's catalog (cmux-action-catalog in Rust), as its dump: the Rust and Swift tests both check
  // that this file is what the app reads.
  const actions: { id: string; surfaces: string[]; mainMenu: string | null }[] = JSON.parse(
    readFileSync(new URL("../../plans/cmux-next/action-catalog.json", import.meta.url), "utf8"),
  ).actions;
  const descriptor = (id: string) => {
    const found = actions.find((action) => action.id === id);
    expect(found, id).toBeDefined();
    return found!;
  };
  // New Cloud Machine…, SSH… and Connect Phone… are command palette rows; Add Machine… is in the
  // File menu and Settings > Devices; Open Cloud… is the profile menu's Cloud row and the palette's.
  expect(descriptor(CONNECT_ACTIONS.cloud).surfaces).toContain("palette");
  expect(descriptor(CONNECT_ACTIONS.phone).surfaces).toContain("palette");
  expect(descriptor(CONNECT_ACTIONS.ssh).surfaces).toContain("palette");
  expect(descriptor(CONNECT_ACTIONS.addMachine).mainMenu).toBe("file");
  expect(descriptor(CONNECT_ACTIONS.cloudPage).surfaces).toContain("palette");
});

test("three pickers: Where's face is where it runs, or the machine picked, with its icon and live dot", async () => {
  await mount(true, shipped);
  const face = () => computerButton()!;
  expect(face().querySelector(".acpmux-env-icon")!.getAttribute("data-kind")).toBe("local");
  expect(face().querySelector(".acpmux-location-label")!.textContent).toBe(t("composer.thisMac"));
  await openMachines();
  await act(async () =>
    rows()
      .find((row) => rowText(row).startsWith("build-cloud"))!
      .click(),
  );
  // A Cloud machine runs in Cloud: Where names the machine itself (no chip beside it), and its
  // accessible name says Cloud too.
  expect(machineButton()).toBeUndefined();
  expect(face().querySelector(".acpmux-location-label")!.textContent).toBe("build-cloud");
  expect(face().getAttribute("aria-label")).toBe(`${t("composer.computer")}: ${t("composer.cloud")} · build-cloud`);
  expect(face().querySelector(".acpmux-env-icon")!.getAttribute("data-kind")).toBe("server");
  // Its live dot: a chat can start there.
  expect(face().querySelector(".acpmux-env-live")!.getAttribute("data-connected")).toBe("true");
});

// The three chips' behaviour (stripLayout `where-machine`, the shipped one).
test("three chips: nothing is required to start, and the machine chip shows only for another machine", async () => {
  const calls = await mount(true, { ...shipped, ...alone });
  const strip = host.querySelector(".acpmux-location-leading")!;
  // Project, then Where; no machine chip on This Mac.
  expect(
    [...strip.querySelectorAll(".acpmux-location-button")]
      .filter((button) => !button.closest("[inert]"))
      .map((button) => button.getAttribute("aria-label")),
  ).toEqual([t("composer.folder"), `${t("composer.computer")}: ${t("composer.thisMac")}`]);
  expect(machineButton()).toBeUndefined();
  // Empty, the folder chip reads No folder as a settled choice, never a dimmed prompt, and a chat
  // starts with it on This Mac (Leo: "and you can also just start with nothing"; 2026-11-09: "this
  // no folder selected should be, like, good as well").
  expect(strip.querySelector(".acpmux-location-label")?.textContent).toBe(t("project.noFolder"));
  expect(strip.querySelector("[data-dim]")).toBeNull();
  // With no other machine, Other devices is just Add Machine….
  await openDevices();
  expect(deviceLabels()).toEqual([t("composer.addMachine")]);
  await act(async () => deviceRows()[0]!.click());
  expect(calls).toEqual([["connect", "addMachine"]]);
  expect(machineButton()).toBeUndefined();
});

test("three pickers: This Mac again puts Where's face back to This Mac", async () => {
  const calls = await mount(true, shipped);
  await pickDevice("gpu-box");
  const label = () => computerButton()?.querySelector(".acpmux-location-label")?.textContent;
  expect(label()).toBe("gpu-box");
  await openPicker();
  await act(async () => popoverRows("where")[0]!.click());
  expect(calls.at(-1)?.[0]).toBe("project");
  expect(machineButton()).toBeUndefined();
  expect(label()).toBe(t("composer.thisMac"));
});

// Leo, 2026-11-04: "after you pick Cloud, like, you shouldn't be seeing the new machine situation.
// Like, we can just get rid of that, right? Because everything's so automatic". Cloud is one pick:
// no machine chip, no New machine row and no New Cloud Machine… step; Send reuses the person's
// machine or makes one (cloud.startChat), and the composer asks nothing on the way.
test("three chips: Cloud picked shows no machine chip and no New machine anywhere", async () => {
  const modes: string[] = [];
  const calls = await mount(true, {
    ...shipped,
    runMode: { mode: "persistent", onMode: (mode: string) => modes.push(mode) },
  });
  await openPicker();
  const cloud = rows().find((row) => row.querySelector('.acpmux-env-row[data-mode="cloud"]'))!;
  await act(async () => cloud.click());
  expect(modes).toEqual(["cloud"]);
  // Picking Cloud starts no setup flow: no New Cloud Machine…, no create, nothing to the host.
  expect(calls).toEqual([]);
  act(() => root?.unmount());
  await mount(true, { ...shipped, runMode: { mode: "cloud", onMode: (mode: string) => modes.push(mode) } });
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: ${t("composer.cloud")}`);
  const strip = host.querySelector(".acpmux-location-leading")!;
  expect(
    [...strip.querySelectorAll(".acpmux-location-button")]
      .filter((button) => !button.closest("[inert]"))
      .map((button) => button.getAttribute("aria-label")),
  ).toEqual([
    t("composer.folder"),
    `${t("composer.computer")}: ${t("composer.cloud")}`,
    // No Environment chip: a Cloud chat's image is Settings > Cloud's Default image (cmux#51731).
  ]);
  expect(machineButton()).toBeUndefined();
  expect(host.textContent ?? "").not.toContain(t("composer.newMachine"));
  // Where, opened again: Cloud checked, one line, and still no New machine or setup row.
  await openPicker();
  expect(popoverLabels("where")).toEqual(whereLabels);
  const text = doc().querySelector(".acpmux-env-popover:not([data-closed])")!.textContent ?? "";
  expect(text).not.toContain(t("composer.newMachine"));
  expect(text).not.toContain(t("composer.newCloudMachine"));
  expect(doc().querySelector(".acpmux-env-popover.acpmux-env-rows-cloud")).toBeNull();
});

test("three pickers: ⌥⌘2 picks the second machine once, and Where names it", async () => {
  const calls = await mount(true, shipped);
  const prompt = host.querySelector("textarea")!;
  prompt.focus();
  await press(prompt, { key: "™", code: "Digit2", altKey: true, metaKey: true });
  expect(calls).toEqual([["project", "/home/dev/model", "gpu-box"]]);
  expect(machineButton()).toBeUndefined();
  expect(computerButton()?.querySelector(".acpmux-location-label")?.textContent).toBe("gpu-box");
  // The same key again changes nothing.
  await press(prompt, { key: "™", code: "Digit2", altKey: true, metaKey: true });
  expect(calls).toHaveLength(1);
});

// The user's screenshot, 2026-11-24: Where said Cloud while a third chip had macbook-pro-189 picked, and
// "1+1" ended in "Claude Code couldn't start" (no_peer, cwd_missing): Send went to that machine with this
// Mac's folder. Where alone says where a chat starts, and Send goes there.
test("three pickers: Where agrees with Send, a machine picked leaves Cloud and Cloud picked leaves the machine", async () => {
  const modes: string[] = [];
  const onMode = (mode: string) => modes.push(mode);
  const calls = await mount(true, {
    ...shipped,
    runMode: { mode: "cloud", onMode },
    onComputer: (computer: string) => calls.push(["computer", computer]),
  });
  // Two pickers, folder and Where: the image is Settings > Cloud's Default image (cmux#51731), never a
  // composer chip.
  const pickers = () =>
    [...host.querySelectorAll(".acpmux-location-leading .acpmux-location-button")]
      .filter((button) => !button.closest("[inert]"))
      .map((button) => button.getAttribute("aria-label"));
  expect(pickers()).toEqual([t("composer.folder"), `${t("composer.computer")}: ${t("composer.cloud")}`]);
  expect(host.querySelector(".acpmux-cloud-env, .acpmux-cloud-env-slot")).toBeNull();
  // Another machine picked from Where while Cloud is the pick: the chat runs there, so Cloud goes.
  await pickDevice("gpu-box");
  expect(calls).toEqual([["project", "/home/dev/model", "gpu-box"]]);
  expect(new Set(modes)).toEqual(new Set(["persistent"]));
  await updateProps({ runMode: { mode: "persistent", onMode } });
  modes.length = 0;
  expect(computerButton()?.querySelector(".acpmux-location-label")?.textContent).toBe("gpu-box");
  expect(pickers()).toHaveLength(2);
  // Cloud picked again: the route comes back to this Mac first, so Send is Cloud's start, not gpu-box's.
  await openPicker();
  await act(async () =>
    rows()
      .find((row) => row.querySelector('.acpmux-env-row[data-mode="cloud"]'))!
      .click(),
  );
  expect(calls.at(-1)).toEqual(["computer", "local"]);
  expect(modes).toEqual(["cloud"]);
  await updateProps({ runMode: { mode: "cloud", onMode } });
  expect(computerButton()?.querySelector(".acpmux-location-label")?.textContent).toBe(t("composer.cloud"));
  expect(machineButton()).toBeUndefined();
  // ⌥⌘2 (a machine picked with no menu open) while Cloud is the pick leaves Cloud too.
  modes.length = 0;
  const prompt = host.querySelector("textarea")!;
  prompt.focus();
  await press(prompt, { key: "™", code: "Digit2", altKey: true, metaKey: true });
  expect(modes).toContain("persistent");
  expect(modes).not.toContain("cloud");
});

test("three pickers: Add Machine… ends Where's machine list, after a pick too, and runs its host action", async () => {
  const calls = await mount(true, shipped);
  await pickDevice("gpu-box");
  // Where, opened again, changes the pick: its machine list still ends in Add Machine….
  await openDevices();
  const add = deviceRows().at(-1)!;
  expect(add.querySelector(".acpmux-menu-label")?.textContent).toBe(t("composer.addMachine"));
  await act(async () => add.click());
  expect(calls.at(-1)).toEqual(["connect", "addMachine"]);
});

test("strip arms: no machine chip in either where-machine arm, and ChatGPT's cloud toggle", async () => {
  // The user, 2026-11-24: three pickers, the machine inside Where. `where-machine-always` no longer
  // adds a fourth chip on This Mac.
  await mount(true, { stripLayout: "where-machine-always" });
  expect(machineButton()).toBeUndefined();
  act(() => root?.unmount());
  await mount(true, { stripLayout: "where-machine-always", runMode: { mode: "cloud", onMode: () => undefined } });
  expect(machineButton()).toBeUndefined();
  act(() => root?.unmount());
  await mount(true, { stripLayout: "cloud-toggle", runMode: { mode: "persistent", onMode: () => undefined } });
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: cosmic-gray`);
  const toggle = chipButton(t("composer.whereRun"))!;
  expect(toggle.getAttribute("aria-label")).toBe(`${t("composer.whereRun")}: ${t("composer.thisMac")}`);
  await act(async () => {
    toggle.dispatchEvent(new dom.window.MouseEvent("pointerdown", { bubbles: true }));
    toggle.click();
  });
  expect(doc().querySelector(".acpmux-env-popover.acpmux-env-rows-run .acpmux-env-heading")?.textContent).toBe(
    t("composer.whereRun"),
  );
  expect(popoverLabels("run")).toEqual([t("composer.thisMac"), t("composer.cloud")]);
  // Cloud picked: the machine chip says Cloud, never New machine (Leo, 2026-11-04: "after you pick Cloud,
  // like, you shouldn't be seeing the new machine situation").
  act(() => root?.unmount());
  await mount(true, { stripLayout: "cloud-toggle", runMode: { mode: "cloud", onMode: () => undefined } });
  expect(computerButton()?.getAttribute("aria-label")).toBe(`${t("composer.computer")}: ${t("composer.cloud")}`);
  expect(host.querySelector(".acpmux-location-leading")?.textContent ?? "").not.toContain(t("composer.newMachine"));
});

test("a started chat keeps the one control, whatever the strip's layout", async () => {
  await mount(true, { ...startedOn("local"), onOffload: () => {}, ...shipped });
  expect(machineButton()).toBeUndefined();
  await openPicker();
  expect(newRows().map(rowText)).toEqual([t("composer.moveToCloud")]);
});

// Leo, 2026-11-03, comparing Claude Desktop's environment menu with ChatGPT's: "imo claude has kinda
// s***ty ways to deal with remote stuff. chatgpt's is better." Claude's menu listed one machine
// twice (two "cmux16" rows) and named rows after folders that never said which machine they were on.
test("one machine is one row: a chat's old peer on a listed machine's host is told apart by its peer", async () => {
  const { knownMachines } = await import("../src/agent-session/acpmux/environments");
  const machines = knownMachines(
    ["cmux16"],
    [
      // An earlier chat reached the same host through a peer acpmux no longer lists.
      { peer: "cmux16-tailnet", host: "cmux16" },
      { peer: "cmux16", host: "cmux16" },
      // A Cloud chat's host acpmux also lists as a peer: the peer's row, once.
      { host: "cmux16", hostKind: "cloud" },
    ],
    { cmux16: "ssh" },
    [],
    { cmux16: true },
    { cmux16: "connected" },
  );
  expect(machines.map((machine) => [machine.id, machine.label])).toEqual([
    ["cmux16", "cmux16"],
    ["cmux16-tailnet", "cmux16 (cmux16-tailnet)"],
  ]);
  const labels = machines.map((machine) => machine.label.toLowerCase());
  expect(new Set(labels).size).toBe(labels.length);
});

const sshSaved = {
  saved: {
    environments: [
      { id: "s1", name: "Projects", kind: "ssh", host: "gpu-box", folder: "/home/dev/Projects", updatedAt: 2 },
      { id: "s2", name: "gpu-box model", kind: "ssh", host: "gpu-box", folder: "/home/dev/model", updatedAt: 1 },
      // Named after the machine, as Claude's second "cmux16" row: its folder, or that it is saved,
      // tells it from the machine's own row.
      { id: "s3", name: "gpu-box", kind: "ssh", host: "gpu-box", folder: "/home/dev/train", updatedAt: 1 },
      { id: "s4", name: "GPU-BOX", kind: "ssh", host: "gpu-box", updatedAt: 1 },
    ],
    onPick: () => undefined,
    onClear: () => undefined,
    onCreate: () => undefined,
    onEdit: () => undefined,
  },
};

test("a saved SSH environment's row and control name its machine, not only its folder", async () => {
  await mount(true, sshSaved);
  await openMachines();
  const saved = rows().filter((row) => row.querySelector(".acpmux-env-saved"));
  // A name that already says the machine is left as it is.
  expect(saved.map((row) => row.querySelector(".acpmux-menu-label")?.textContent)).toEqual([
    "Projects · gpu-box",
    "gpu-box model",
    "gpu-box · train",
    `GPU-BOX · ${t("composer.envSaved")}`,
  ]);
  // No two rows of Machines… read the same.
  const labels = rows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent?.toLowerCase());
  expect(new Set(labels).size).toBe(labels.length);
  // Still one line each.
  for (const row of saved) expect(row.querySelectorAll(".acpmux-menu-text > *")).toHaveLength(1);
  act(() => root?.unmount());
  await mount(true, { saved: { ...sshSaved.saved, current: "s1" } });
  expect(computerButton()!.getAttribute("aria-label")).toBe(`${t("composer.computer")}: Projects · gpu-box`);
});

test("a folder pick that is a saved folder-only environment still picks the folder, then the environment", async () => {
  // Cloud sends the project's folder (NewTabScreen envFolder): the pick must reach `onProject` too.
  const picks: string[] = [];
  const calls = await mount(true, {
    saved: {
      environments: [{ id: "f1", name: "cmux", kind: "local", folder: "/Users/you/src/cmux", updatedAt: 1 }],
      onPick: (id: string) => picks.push(id),
      onClear: () => undefined,
      onCreate: () => undefined,
      onEdit: () => undefined,
    },
  });
  const folder = host.querySelector<HTMLButtonElement>(
    `.acpmux-composer-context button[aria-label="${t("composer.folder")}"]`,
  )!;
  await act(async () => folder.click());
  const item = doc().querySelector<HTMLElement>('.acpmux-location-row[title="/Users/you/src/cmux"]')!;
  await act(async () => (item.closest<HTMLElement>('[role="option"]') ?? item).click());
  expect(calls).toEqual([["project", "/Users/you/src/cmux", undefined]]);
  expect(picks).toEqual(["f1"]);
});

test("a saved folder-only environment picked after another machine shows This Mac, where it starts", async () => {
  const folderOnly = {
    environments: [{ id: "f1", name: "cmux", kind: "local", folder: "/Users/you/src/cmux", updatedAt: 1 }],
    onPick: () => undefined,
    onClear: () => undefined,
    onCreate: () => undefined,
    onEdit: () => undefined,
  };
  await mount(true, { saved: folderOnly });
  await openMachines();
  await act(async () =>
    machineRows()
      .find((row) => rowText(row).startsWith("gpu-box"))!
      .click(),
  );
  expect(computerButton()!.getAttribute("aria-label")).toBe(`${t("composer.computer")}: gpu-box`);
  // Create environment saved (or the list picked) the folder-only one: it starts on This Mac.
  await updateProps({ saved: { ...folderOnly, current: "f1" } });
  expect(computerButton()!.getAttribute("aria-label")).toBe(`${t("composer.computer")}: ${t("composer.thisMac")}`);
  const folder = host.querySelector<HTMLButtonElement>(
    `.acpmux-composer-context button[aria-label="${t("composer.folder")}"]`,
  );
  expect(folder?.textContent).toContain("cmux");
});

test("three pickers: Where's machine list holds machines only, never a saved environment, and a folder-only pick is This Mac", async () => {
  const savedBoth = {
    environments: [
      { id: "f1", name: "cmux", kind: "local", folder: "/Users/you/src/cmux", updatedAt: 1 },
      { id: "s1", name: "Projects", kind: "ssh", host: "gpu-box", folder: "/home/dev/Projects", updatedAt: 2 },
    ],
    onPick: () => undefined,
    onClear: () => undefined,
    onCreate: () => undefined,
    onEdit: () => undefined,
  };
  await mount(true, { ...shipped, saved: savedBoth });
  await pickDevice("gpu-box");
  expect(machineButton()).toBeUndefined();
  await openDevices();
  expect(deviceLabels()).toContain("gpu-box");
  const text = doc().querySelector(".acpmux-env-popover.acpmux-env-devices")!.textContent ?? "";
  for (const name of ["cmux", "Projects", t("composer.envSaved")]) expect(text, name).not.toContain(name);
  // The folder-only one picked (Create environment, or the folder menu): This Mac.
  await updateProps({ saved: { ...savedBoth, current: "f1" } });
  expect(computerButton()!.getAttribute("aria-label")).toBe(`${t("composer.computer")}: ${t("composer.thisMac")}`);
  expect(machineButton()).toBeUndefined();
});

// Leo, 2026-11-09, of the machine chip's list ending in four retired lanes, each "Reconnecting": "Those are
// being retired; drop retired and unreachable machines from the list, or group them at the bottom." acpmux
// keeps no retired flag on a peer, so a machine it has not reached for UNAVAILABLE_AFTER_MS is grouped.
test("the machine list groups machines acpmux has not reached for a while under a collapsed Unavailable row", async () => {
  const { UNAVAILABLE_AFTER_MS } = await import("../src/agent-session/acpmux/environments");
  const now = Date.now();
  const peers = ["gpu-box", "lane-1", "lane-2", "lane-3", "lane-4", "lane-5"];
  await mount(true, {
    stripLayout: "where-machine",
    sessions: [],
    peers,
    peerKinds: Object.fromEntries(peers.map((peer) => [peer, "ssh"])),
    // The person's own machines: acpmux's `own` beats the numbered names, which would put the lanes behind Agent machines (#56975).
    peerGroups: Object.fromEntries(peers.map((peer) => [peer, "own"])),
    peerConnected: {
      "gpu-box": true,
      "lane-1": false,
      "lane-2": false,
      "lane-3": false,
      "lane-4": false,
      "lane-5": false,
    },
    peerStates: {
      "gpu-box": "connected",
      "lane-1": "reconnecting",
      "lane-2": "reconnecting",
      "lane-3": "offline",
      // Just dropped: it keeps its row in place while acpmux dials again.
      "lane-4": "reconnecting",
      // On its way up: never grouped.
      "lane-5": "connecting",
    },
    peerLinks: {
      "lane-1": { link: "reconnecting", since: now - UNAVAILABLE_AFTER_MS - 1 },
      "lane-2": { link: "reconnecting", since: now - 3 * UNAVAILABLE_AFTER_MS },
      "lane-3": { link: "offline" },
      "lane-4": { link: "reconnecting", since: now - 1000 },
      "lane-5": { link: "connecting", since: now - 3 * UNAVAILABLE_AFTER_MS },
    },
  });
  // Where > Other devices opens the person's machines.
  const where = [...host.querySelectorAll<HTMLButtonElement>(".acpmux-location-button")].find((button) =>
    (button.getAttribute("aria-label") ?? "").includes(t("composer.computer")),
  );
  expect(where).toBeTruthy();
  await act(async () => {
    where!.dispatchEvent(new dom.window.MouseEvent("pointerdown", { bubbles: true }));
    where!.click();
  });
  const devices = rows().find((row) => row.querySelector('[data-action="otherDevices"]'));
  expect(devices, "no Other devices row").toBeTruthy();
  await act(async () => devices!.click());
  const labels = () => deviceRows().map(rowText);
  // Each says how it connects (SSH) under its name; the one a chat can start on keeps its ⌥⌘ key
  // (Where owns the strip's digits).
  const ssh = t("composer.envSSH");
  expect(labels()).toEqual([
    `gpu-box${ssh}${t("composer.envConnected")}⌥⌘2`,
    // Just dropped or on its way up: drawn as ready, no Reconnecting or Connecting word (#55968).
    `lane-4${ssh}${t("composer.envConnected")}`,
    `lane-5${ssh}${t("composer.envConnected")}`,
    t("composer.envUnavailableGroup", { n: 3 }),
    t("composer.addMachine"),
  ]);
  expect(unavailableRow()?.getAttribute("aria-expanded")).toBe("false");
  // Opening the group shows them in place, greyed, above Add Machine…; the list stays open.
  await openUnavailable();
  expect(doc().querySelector(".acpmux-env-popover")).not.toBeNull();
  expect(labels().slice(3)).toEqual([
    t("composer.envUnavailableGroup", { n: 3 }),
    `lane-1${ssh}${t("header.reconnecting")}`,
    `lane-2${ssh}${t("header.reconnecting")}`,
    `lane-3${ssh}${t("composer.envNotConnected")}`,
    t("composer.addMachine"),
  ]);
  expect(unavailableRow()?.getAttribute("aria-expanded")).toBe("true");
});

test("a search lists an unavailable machine in place, so a machine is always found by name", async () => {
  const { groupUnavailableRows } = await import("../src/agent-session/acpmux/environmentPickerModel");
  const base = {
    rows: ["local", "a", "b", "c"],
    actions: ["add"],
    unavailable: (value: string) => value === "b" || value === "c",
    toggle: "toggle",
    expanded: false,
  };
  expect(groupUnavailableRows({ ...base, searching: false, group: "collapsed" })).toEqual({
    rows: ["local", "a", "toggle", "add"],
    count: 2,
  });
  expect(groupUnavailableRows({ ...base, searching: true, group: "collapsed" }).rows).toEqual([
    "local",
    "a",
    "b",
    "c",
    "add",
  ]);
  // The current pick is never hidden: it keeps its place.
  expect(
    groupUnavailableRows({ ...base, kept: "b", searching: false, group: "collapsed", expanded: true }).rows,
  ).toEqual(["local", "a", "b", "toggle", "c", "add"]);
  expect(groupUnavailableRows({ ...base, searching: false, group: "after-add" }).rows).toEqual([
    "local",
    "a",
    "add",
    "toggle",
  ]);
  expect(groupUnavailableRows({ ...base, searching: false, group: "hidden" }).rows).toEqual(["local", "a", "add"]);
  expect(groupUnavailableRows({ ...base, searching: false, group: "inline" }).rows).toEqual([
    "local",
    "a",
    "b",
    "c",
    "add",
  ]);
});

test("a machine is unavailable once acpmux has not reached it for a while; one on its way up, asleep or this Mac never", async () => {
  const { environmentUnavailable, UNAVAILABLE_AFTER_MS } = await import("../src/agent-session/acpmux/environments");
  const now = 10 * UNAVAILABLE_AFTER_MS;
  const machine = (extra: Record<string, unknown>) => ({ id: "m", label: "m", kind: "ssh" as const, ...extra });
  expect(environmentUnavailable(machine({ state: "reconnecting", downSince: now - UNAVAILABLE_AFTER_MS }), now)).toBe(
    true,
  );
  expect(environmentUnavailable(machine({ state: "reconnecting", downSince: now - 1 }), now)).toBe(false);
  expect(environmentUnavailable(machine({ state: "offline" }), now)).toBe(true);
  expect(environmentUnavailable(machine({ state: "authFailed" }), now)).toBe(true);
  expect(environmentUnavailable(machine({ state: "connecting" }), now)).toBe(false);
  expect(environmentUnavailable(machine({ state: "degraded" }), now)).toBe(false);
  expect(environmentUnavailable(machine({ state: "paused" }), now)).toBe(false);
  expect(environmentUnavailable(machine({ state: "connected" }), now)).toBe(false);
  // A chat's machine acpmux no longer lists.
  expect(environmentUnavailable(machine({ connected: false }), now)).toBe(true);
  // A Cloud chat's host acpmux does not list: nothing is known.
  expect(environmentUnavailable(machine({ kind: "cloud" }), now)).toBe(false);
  expect(environmentUnavailable({ id: "local", label: "Mac", kind: "local" }, now)).toBe(false);
});

test("a machine that crosses the unavailable time while the list is closed is grouped in the frame the list opens", async () => {
  const { UNAVAILABLE_AFTER_MS } = await import("../src/agent-session/acpmux/environments");
  const realNow = Date.now;
  const start = realNow();
  let now = start;
  Date.now = () => now;
  try {
    await mount(true, {
      peerConnected: { "gpu-box": false, "cloud-1": true },
      peerStates: { "gpu-box": "reconnecting", "cloud-1": "connected" },
      peerLinks: { "gpu-box": { link: "reconnecting", since: start - 1000 } },
    });
    await openMachines();
    expect(unavailableRow()).toBeNull();
    await press(doc().querySelector(".acpmux-env-popover input")!, { key: "Escape" });
    now = start + UNAVAILABLE_AFTER_MS;
    await openMachines();
    // Grouped at once: no gpu-box row drawn and then shrunk away.
    expect(unavailableRow()?.textContent).toBe(t("composer.envUnavailableGroup", { n: 1 }));
    expect(machineRows().map((row) => row.querySelector(".acpmux-menu-label")?.textContent)).not.toContain("gpu-box");
    expect(doc().querySelector(".acpmux-env-popover [data-row-motion]")).toBeNull();
  } finally {
    Date.now = realNow;
  }
});

// The machine chip's live dot while the picked machine's link dips and comes back on its own (Leo,
// 2026-11-14: "i also want all our connectivity stuff to shut up and load faster"): a link that comes
// up in 0.8 s or heals in 6 s never draws "Not connected"; one down for 15 s says so once it has lasted
// the shared bound (ui/lasting.ts CONNECTION_QUIET_MS), and a refused sign-in says so at once.
test("three pickers: the picked machine's dot on Where stays quiet through a link that comes back inside the bound", async () => {
  const { CONNECTION_QUIET_MS } = await import("../src/ui/lasting");
  await mount(true, shipped);
  const prompt = host.querySelector("textarea")!;
  prompt.focus();
  await press(prompt, { key: "™", code: "Digit2", altKey: true, metaKey: true });
  expect(computerButton()?.querySelector(".acpmux-location-label")?.textContent).toBe("gpu-box");
  const dot = () => computerButton()?.querySelector(".acpmux-env-live");
  const notConnected = () => dot()?.getAttribute("data-connected") === "false";
  const link = (state: string) => () =>
    updateProps({ peerConnected: { "gpu-box": state === "connected" }, peerStates: { "gpu-box": state } });
  jest.useFakeTimers();
  try {
    const timeline = (down: string, healsAt: number) => [
      { at: 0, apply: link(down) },
      { at: healsAt, apply: link("connected") },
    ];
    // Measured in full before any assertion, so a regression prints every number the PR table quotes.
    const shown = [
      await labelExposure("machine-chip.connect-800ms", timeline("connecting", 800), 2_000, notConnected),
      await labelExposure("machine-chip.reconnect-6s", timeline("reconnecting", 6_000), 8_000, notConnected),
      await labelExposure("machine-chip.lasting-15s", timeline("reconnecting", 15_000), 17_000, notConnected),
    ];
    expect(shown).toEqual([0, 0, 15_000 - CONNECTION_QUIET_MS]);
    expect(dot()?.getAttribute("data-connected")).toBe("true");
    // A refused sign-in needs the person: it is said at once. The daemon sends it as the whole link
    // word with the older state word folded to "offline" (peer_state.rs MachineLink::folded).
    await updateProps({
      peerConnected: { "gpu-box": false },
      peerStates: { "gpu-box": "offline" },
      peerLinks: { "gpu-box": { link: "authFailed", since: Date.now() } },
    });
    expect(notConnected()).toBe(true);
  } finally {
    jest.useRealTimers();
  }
});

test("probe repro: with Cloud picked, pressing This Mac in Where makes the chat this Mac's (start-matrix-gui tm_sf_pick_folder)", async () => {
  const modes: string[] = [];
  const onMode = (mode: string) => modes.push(mode);
  await mount(true, { ...shipped, runMode: { mode: "cloud", onMode } });
  await openPicker();
  const names = rows().map(rowText);
  const thisMac = rows().find((row) => rowText(row).startsWith(t("composer.thisMac")));
  expect(thisMac, names.join(" | ")).toBeTruthy();
  await act(async () => thisMac!.click());
  expect(modes).toEqual(["persistent"]);
});
