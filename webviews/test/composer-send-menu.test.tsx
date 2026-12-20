// Send's menu (composer/SendMenu.tsx): a right-click or a long press on the composer's Send lists
// the ways the draft can go, Send, Queue for later and Send in side chat, each with the key that
// sends it that way from the prompt. Each row runs the composer's own path for it: Send as the
// button sends, Queue for later as ⌘Return queues behind a running turn, Send in side chat as
// `/side <prompt>` forks the chat. A way the chat cannot take now has no row. A long press opens the
// menu and does not send; a click still sends.
import { afterAll, afterEach, beforeAll, expect, jest, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { ComposerHandle } from "../src/agent-session/acpmux/Composer";
import type { CmuxCommand, CmuxCommandResult } from "../src/agent-session/acpmux/cmuxCommands";
import type { SendChoice } from "../src/agent-session/acpmux/composer/sendMenuModel";
import type { PopupHost } from "../src/ui/popupHost";
import type { NativePopupEvent, NativePopupModel } from "../src/ui/popupProtocol";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat, user } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { LONG_PRESS_MS } = await importWithDom(() => import("../src/agent-session/acpmux/composer/SendMenu"));
const { SEND_KEYS, sendChoiceForKey, sendMenuChoices } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/sendMenuModel"),
);
const { composerSettingsSnapshot, DEFAULT_COMPOSER, registerFollowUpModeHost, setComposerSettings } =
  await importWithDom(() => import("../src/agent-session/acpmux/composerSettings"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "KeyboardEvent",
  "MouseEvent",
  "InputEvent",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  const { window } = dom;
  Object.assign(scope, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
    KeyboardEvent: window.KeyboardEvent,
    MouseEvent: window.MouseEvent,
    InputEvent: window.InputEvent,
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  document.body.querySelectorAll(".ui-context-menu-backdrop").forEach((node) => node.remove());
  registerFollowUpModeHost(undefined);
  setComposerSettings({ followUpMode: DEFAULT_COMPOSER.followUpMode });
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

type Sent = { text: string; steer?: boolean };

// Each test is its own chat, so no draft kept for one chat comes back in the next test.
let chats = 0;

function idle(): AcpmuxSnapshot {
  const sessionId = `send-menu-${++chats}`;
  return noChat([], {
    sessionId,
    summary: {
      sessionId,
      harness: "claude",
      cwd: "/Users/you/src/app",
      turnCount: 1,
      steering: true,
    },
    rows: [user("Add retries", 1)],
    canFork: true,
  });
}

/** A turn runs, with an agent that takes Return into it: Send steers, ⌘Return queues. */
function working(): AcpmuxSnapshot {
  return { ...idle(), isWorking: true };
}

/** Renders the composer over `snapshot` with `typed` in the prompt; `side`: `/side` can fork it. */
async function composer(snapshot: AcpmuxSnapshot, typed: string, side = true) {
  const sent: Sent[] = [];
  const commands: { command: string; args?: string }[] = [];
  let handle: ComposerHandle | null = null;
  const { createRoot } = await import("react-dom/client");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <Composer
        handle={(value) => void (handle = value)}
        snapshot={snapshot}
        sessionId={snapshot.sessionId}
        chips={Chips}
        onSend={(text, _attachments, steer) => {
          sent.push({ text, steer });
          return true;
        }}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
        onCmuxCommand={(command: CmuxCommand, args?: string): CmuxCommandResult => {
          commands.push({ command: command.name, args });
          return true;
        }}
        sendsToSide={side}
        localName="studio"
        projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
      />,
    ),
  );
  await act(async () => handle!.restore(typed, []));
  const field = host.querySelector<HTMLElement>("[role=combobox]")!;
  const send = () => host.querySelector<HTMLButtonElement>("button.acpmux-send")!;
  return { field, send, sent, commands };
}

/** Right-clicks Send, as the pointer's secondary button does. */
async function rightClick(button: HTMLElement) {
  const box = button.getBoundingClientRect();
  await act(async () => {
    button.dispatchEvent(
      new window.MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: box.left,
        clientY: box.top,
      }),
    );
  });
}

const menu = () => document.querySelector<HTMLElement>('[role="menu"]');
/** Each row's name and the key it draws (its KeyHint's raw keys, as the native menu reads them). */
const rows = () =>
  [...(menu()?.querySelectorAll<HTMLElement>('[role="menuitem"]') ?? [])].map((row) => ({
    label: row.getAttribute("aria-label"),
    key: row.querySelector(".ui-menu-shortcut .ui-key-hint, .ui-key-hint.ui-menu-shortcut")?.getAttribute("data-keys"),
  }));
const row = (label: string) =>
  [...(menu()?.querySelectorAll<HTMLElement>('[role="menuitem"]') ?? [])].find(
    (item) => item.getAttribute("aria-label") === label,
  )!;

const key = (choice: SendChoice) =>
  new window.KeyboardEvent("keydown", {
    key: "Enter",
    keyCode: 13,
    bubbles: true,
    cancelable: true,
    metaKey: SEND_KEYS[choice]!.meta,
    altKey: SEND_KEYS[choice]!.alt,
  });

test("a right-click on Send while a turn runs lists Send, Queue for later and Send in side chat with their keys", async () => {
  const { send, sent } = await composer(working(), "Also cover the timeout path");
  await rightClick(send());
  expect(rows()).toEqual([
    { label: "Send", key: "↩" },
    { label: "Queue for Later", key: "⌘↩" },
    { label: "Send in Side Chat", key: undefined },
  ]);
  expect(sent).toEqual([]);
});

test("an idle chat has no Queue for later: Send already sends at once", async () => {
  const { send } = await composer(idle(), "Add retries");
  await rightClick(send());
  expect(rows().map((each) => each.label)).toEqual(["Send", "Send in Side Chat"]);
});

test("a chat that cannot fork has no Send in side chat row, never a disabled one", async () => {
  const { send } = await composer(working(), "Also cover the timeout path", false);
  await rightClick(send());
  expect(rows().map((each) => each.label)).toEqual(["Send", "Queue for Later"]);
  expect(menu()?.querySelector("[disabled]")).toBeNull();
});

test("with Send its only way, a right-click opens no send menu", async () => {
  const { send } = await composer(idle(), "Add retries", false);
  await rightClick(send());
  expect(menu()?.querySelector('[aria-label="Send"]') ?? null).toBeNull();
});

test("Send steers the running turn, as the button does", async () => {
  const { send, sent } = await composer(working(), "Also cover the timeout path");
  await rightClick(send());
  await act(async () => row("Send").click());
  expect(sent).toEqual([{ text: "Also cover the timeout path", steer: true }]);
  expect(menu()).toBeNull();
});

// The slot's rules and the gallery read Send's place: the reserved send cell
// (`.acpmux-composer-actions > .acpmux-send-slot > .acpmux-send`, composer/SendSlotGlyph.tsx SendSlot)
// is the action slot's own child, and the menu adds nothing around Send or after it in that cell.
// (This test's chat has no mic.)
test("the menu draws no element around Send or after it: Send stays the send cell's only child", async () => {
  const { send } = await composer(working(), "Also cover the timeout path");
  const cell = send().parentElement;
  expect(cell?.classList.contains("acpmux-send-slot")).toBe(true);
  expect(cell?.parentElement?.classList.contains("acpmux-composer-actions")).toBe(true);
  expect(send().nextElementSibling).toBeNull();
  expect(cell?.nextElementSibling).toBeNull();
});

test("Queue for later queues the prompt behind the turn, as ⌘Return does", async () => {
  const { send, sent } = await composer(working(), "Also cover the timeout path");
  await rightClick(send());
  await act(async () => row("Queue for Later").click());
  expect(sent).toEqual([{ text: "Also cover the timeout path", steer: false }]);
  expect(menu()).toBeNull();
});

test("Send in side chat runs /side with the draft as its prompt and sends nothing here", async () => {
  const { send, sent, commands } = await composer(working(), "Try the other parser");
  await rightClick(send());
  await act(async () => row("Send in Side Chat").click());
  expect(commands).toEqual([{ command: "side", args: "Try the other parser" }]);
  expect(sent).toEqual([]);
});

test("a long press on Send opens the menu and its release does not send", async () => {
  const { send, sent } = await composer(working(), "Also cover the timeout path");
  const button = send();
  jest.useFakeTimers();
  try {
    await act(async () => {
      button.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    });
    await act(async () => void jest.advanceTimersByTime(LONG_PRESS_MS - 1));
    expect(menu()).toBeNull();
    await act(async () => void jest.advanceTimersByTime(1));
  } finally {
    jest.useRealTimers();
  }
  expect(rows().map((each) => each.label)).toEqual(["Send", "Queue for Later", "Send in Side Chat"]);
  await act(async () => {
    button.dispatchEvent(new window.MouseEvent("pointerup", { bubbles: true, button: 0 }));
    button.dispatchEvent(new window.MouseEvent("click", { bubbles: true, cancelable: true, button: 0, detail: 1 }));
  });
  expect(sent).toEqual([]);
});

// A press released where the page never hears it (over another window, after a switch away) ends on
// the window's own blur or on the next move with no button down: the held time stops there.
for (const release of ["the window's blur", "a move with no button down"] as const)
  test(`a press on Send ended by ${release} opens no menu once the long press would have`, async () => {
    const { send, sent } = await composer(working(), "Also cover the timeout path");
    const button = send();
    jest.useFakeTimers();
    try {
      await act(async () => {
        button.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true, button: 0, buttons: 1 }));
      });
      await act(async () => void jest.advanceTimersByTime(LONG_PRESS_MS / 2));
      await act(async () => {
        if (release === "the window's blur") window.dispatchEvent(new window.FocusEvent("blur"));
        else document.body.dispatchEvent(new window.MouseEvent("pointermove", { bubbles: true, buttons: 0 }));
      });
      await act(async () => void jest.advanceTimersByTime(LONG_PRESS_MS));
    } finally {
      jest.useRealTimers();
    }
    expect(menu()).toBeNull();
    expect(sent).toEqual([]);
  });

test("a click on Send still sends at once, with no menu", async () => {
  const { send, sent } = await composer(working(), "Also cover the timeout path");
  const button = send();
  await act(async () => {
    button.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    button.dispatchEvent(new window.MouseEvent("pointerup", { bubbles: true, button: 0 }));
    button.click();
  });
  expect(sent).toEqual([{ text: "Also cover the timeout path", steer: true }]);
  expect(menu()).toBeNull();
});

test("Return and Command-Return keep their send actions", async () => {
  const steer = await composer(working(), "now");
  await act(async () => void steer.field.dispatchEvent(key("send")));
  expect(steer.sent).toEqual([{ text: "now", steer: true }]);
  act(() => root?.unmount());
  root = undefined;

  const queue = await composer(working(), "later");
  await act(async () => void queue.field.dispatchEvent(key("queue")));
  expect(queue.sent).toEqual([{ text: "later", steer: false }]);
});

for (const side of [true, false]) {
  for (const modifier of ["altKey", "shiftKey"] as const) {
    test(`${modifier}+Return inserts a line without sending (side chat available: ${side})`, async () => {
      const { field, sent, commands } = await composer(working(), "first line", side);
      // Keep the real Composer -> MarkdownField event path: the parent used to consume Alt+Enter.
      await act(async () => {
        field.dispatchEvent(
          new window.KeyboardEvent("keydown", {
            key: "Enter",
            keyCode: 13,
            bubbles: true,
            cancelable: true,
            [modifier]: true,
          }),
        );
      });
      expect(field.querySelectorAll("p")).toHaveLength(2);
      expect(field.textContent).toBe("first line");
      expect(sent).toEqual([]);
      expect(commands).toEqual([]);
    });
  }
}

test("the menu's keys are Return forms the app leaves to the composer, read back as the same way", () => {
  // KeyBindingDefaults.textInputKeys, as the action catalog exports it: no app binding takes these
  // from a focused prompt, so the keys drawn on the rows are free there.
  const catalog = JSON.parse(readFileSync(join(import.meta.dir, "../../plans/cmux-next/action-catalog.json"), "utf8"));
  const textInput = (catalog.key_binding_defaults.text_input_keys as { key: string; modifiers: string[] }[]).map(
    (each) => `${[...each.modifiers].sort().join("+")}|${each.key}`,
  );
  for (const choice of Object.keys(SEND_KEYS) as SendChoice[]) {
    const binding = SEND_KEYS[choice];
    if (!binding) continue;
    const { meta, alt } = binding;
    const modifiers = [...(meta ? ["cmd"] : []), ...(alt ? ["opt"] : [])].sort().join("+");
    expect(textInput).toContain(`${modifiers}|\r`);
    expect(
      sendChoiceForKey(
        {
          key: "Enter",
          metaKey: meta,
          altKey: alt,
          shiftKey: false,
          ctrlKey: false,
        },
        choice === "steer" ? "queue" : "steer",
      ),
    ).toBe(choice);
  }
  // Shift-Return and Option-Return add a line; neither sends.
  expect(
    sendChoiceForKey({
      key: "Enter",
      metaKey: false,
      altKey: true,
      shiftKey: false,
      ctrlKey: false,
    }),
  ).toBe(undefined);
  expect(
    sendChoiceForKey({
      key: "Enter",
      metaKey: false,
      altKey: false,
      shiftKey: true,
      ctrlKey: false,
    }),
  ).toBe(undefined);
});

const checkboxRows = () =>
  [...(menu()?.querySelectorAll<HTMLElement>('[role="menuitemcheckbox"]') ?? [])].map((item) => ({
    label: item.getAttribute("aria-label"),
    checked: item.getAttribute("aria-checked"),
  }));
const checkboxRow = (label: string) =>
  [...(menu()?.querySelectorAll<HTMLElement>('[role="menuitemcheckbox"]') ?? [])].find(
    (item) => item.getAttribute("aria-label") === label,
  )!;

test("in queue mode while a turn runs, Send menu offers Steer Now ⌘↩ and checked Queue Follow-Ups on Return", async () => {
  setComposerSettings({ followUpMode: "queue" });
  const { send, sent } = await composer(working(), "Steer this in");
  await rightClick(send());
  expect(rows()).toEqual([
    { label: "Send", key: "↩" },
    { label: "Steer Now", key: "⌘↩" },
    { label: "Send in Side Chat", key: undefined },
  ]);
  expect(menu()?.querySelector("hr.ui-separator")).not.toBeNull();
  expect(checkboxRows()).toEqual([{ label: "Queue Follow-Ups on Return", checked: "true" }]);

  await act(async () => row("Steer Now").click());
  expect(sent).toEqual([{ text: "Steer this in", steer: true }]);
  expect(menu()).toBeNull();
});

test("in queue mode while a turn runs, Send in the Send menu queues behind the turn", async () => {
  setComposerSettings({ followUpMode: "queue" });
  const { send, sent } = await composer(working(), "Hold until later");
  await rightClick(send());
  await act(async () => row("Send").click());
  expect(sent).toEqual([{ text: "Hold until later", steer: false }]);
});

test("toggling Queue Follow-Ups on Return from Send menu persists via host and flips Queue for Later <-> Steer Now", async () => {
  const writes: string[] = [];
  registerFollowUpModeHost((mode) => void writes.push(mode));
  const { send } = await composer(working(), "Check retry path");
  await rightClick(send());
  expect(rows()).toEqual([
    { label: "Send", key: "↩" },
    { label: "Queue for Later", key: "⌘↩" },
    { label: "Send in Side Chat", key: undefined },
  ]);
  expect(checkboxRows()).toEqual([{ label: "Queue Follow-Ups on Return", checked: "false" }]);

  await act(async () => checkboxRow("Queue Follow-Ups on Return").click());
  expect(writes).toEqual(["queue"]);
  expect(composerSettingsSnapshot().followUpMode).toBe("queue");
  expect(menu()).toBeNull();

  await rightClick(send());
  expect(rows()).toEqual([
    { label: "Send", key: "↩" },
    { label: "Steer Now", key: "⌘↩" },
    { label: "Send in Side Chat", key: undefined },
  ]);
  expect(checkboxRows()).toEqual([{ label: "Queue Follow-Ups on Return", checked: "true" }]);

  await act(async () => checkboxRow("Queue Follow-Ups on Return").click());
  expect(writes).toEqual(["queue", "steer"]);
  expect(composerSettingsSnapshot().followUpMode).toBe("steer");
});

test("idle chat and non-steering agent omit Queue Follow-Ups on Return from Send menu", async () => {
  const idleView = await composer(idle(), "Add retries");
  await rightClick(idleView.send());
  expect(checkboxRows()).toEqual([]);
  act(() => root?.unmount());
  root = undefined;

  const base = working();
  const nonSteering: AcpmuxSnapshot = {
    ...base,
    summary: { ...base.summary!, steering: false },
  };
  const nonSteeringView = await composer(nonSteering, "Cannot steer");
  await rightClick(nonSteeringView.send());
  expect(rows().map((each) => each.label)).toEqual(["Send", "Send in Side Chat"]);
  expect(checkboxRows()).toEqual([]);
});

test("composer right-click menu toggles Queue Follow-Ups on Return and omits it on non-steering agents", async () => {
  const writes: string[] = [];
  registerFollowUpModeHost((mode) => void writes.push(mode));
  const { field } = await composer(working(), "Draft");
  await rightClick(field);
  expect(checkboxRows()).toEqual([
    { label: "Scroll to Bottom When I Send", checked: "true" },
    { label: "Queue Follow-Ups on Return", checked: "false" },
  ]);

  await act(async () => checkboxRow("Queue Follow-Ups on Return").click());
  expect(writes).toEqual(["queue"]);
  expect(composerSettingsSnapshot().followUpMode).toBe("queue");

  await rightClick(field);
  expect(checkboxRows()).toEqual([
    { label: "Scroll to Bottom When I Send", checked: "true" },
    { label: "Queue Follow-Ups on Return", checked: "true" },
  ]);

  act(() => root?.unmount());
  root = undefined;
  const base = working();
  const nonSteering: AcpmuxSnapshot = {
    ...base,
    summary: { ...base.summary!, steering: false },
  };
  const nonSteeringView = await composer(nonSteering, "Draft");
  await rightClick(nonSteeringView.field);
  expect(checkboxRows()).toEqual([{ label: "Scroll to Bottom When I Send", checked: "true" }]);
});

test("SendMenu native popup model includes separator and checked Queue Follow-Ups on Return row", async () => {
  const { SendMenu } = await import("../src/agent-session/acpmux/composer/SendMenu");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { createRoot } = await import("react-dom/client");
  const opened: NativePopupModel[] = [];
  let toggled = 0;
  let emit: ((event: NativePopupEvent) => void) | undefined;
  const popupHost: PopupHost = {
    native: {
      show: async (model) => {
        opened.push(model);
        return { shown: true };
      },
      update() {},
      hide() {},
      listen(listener) {
        emit = listener;
        return () => {
          emit = undefined;
        };
      },
    },
    show: async () => ({}),
    update() {},
    hide() {},
    owner: () => null,
    listen: () => () => {},
  };
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <UiProvider container={host} popupHost={popupHost}>
        <SendMenu
          choices={sendMenuChoices({ draft: true, sendSteers: false, sendQueues: true, side: true })}
          onChoose={() => {}}
          followUpToggle={{ checked: true, onToggle: () => void (toggled += 1) }}
        >
          <button type="button" className="acpmux-send">
            Send
          </button>
        </SendMenu>
      </UiProvider>,
    ),
  );
  await rightClick(host.querySelector<HTMLButtonElement>("button.acpmux-send")!);
  await act(async () => await Promise.resolve());
  expect(opened).toHaveLength(1);
  const model = opened[0]!;
  expect(
    model.rows.map((each) => ({
      id: each.id,
      kind: each.kind,
      label: each.label,
      checked: each.checked,
      shortcut: each.shortcut,
    })),
  ).toEqual([
    { id: "send", kind: "action", label: "Send", checked: undefined, shortcut: "↩" },
    { id: "steer", kind: "action", label: "Steer Now", checked: undefined, shortcut: "⌘↩" },
    { id: "side", kind: "action", label: "Send in Side Chat", checked: undefined, shortcut: undefined },
    expect.objectContaining({ kind: "separator", label: "" }),
    {
      id: "queueFollowUpsOnReturn",
      kind: "action",
      label: "Queue Follow-Ups on Return",
      checked: true,
      shortcut: undefined,
    },
  ]);
  await act(async () => {
    emit?.({ type: "pick", popupId: model.id, revision: model.revision, id: "queueFollowUpsOnReturn" });
  });
  expect(toggled).toBe(1);
});

test("Send still offers the follow-up toggle alone when no alternate send is available", async () => {
  const { SendMenu } = await import("../src/agent-session/acpmux/composer/SendMenu");
  const { createRoot } = await import("react-dom/client");
  let toggled = false;
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <SendMenu choices={[]} onChoose={() => {}} followUpToggle={{ checked: false, onToggle: () => (toggled = true) }}>
        <button type="button" className="acpmux-send">
          Send
        </button>
      </SendMenu>,
    ),
  );
  await rightClick(host.querySelector<HTMLButtonElement>("button.acpmux-send")!);
  expect(checkboxRows()).toEqual([{ label: "Queue Follow-Ups on Return", checked: "false" }]);
  expect(menu()?.querySelector('[role="separator"]')).toBeNull();
  await act(async () => checkboxRow("Queue Follow-Ups on Return").click());
  expect(toggled).toBe(true);
});
