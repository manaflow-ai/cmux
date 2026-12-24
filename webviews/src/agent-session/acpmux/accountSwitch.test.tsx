// Switching a chat's account from the model picker (QuickModelColumns.tsx, useAccountList): a started
// chat asks first and only a confirmed switch reaches acpmux; a chat with no message switches at once.
import { afterEach, expect, test } from "bun:test";
import React, { act, useMemo, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../test/support/domTeardown";
import type { ChatAccounts } from "./chatAccounts";
import type { AcpmuxSnapshot } from "./model";
import type { QuickFamily } from "./quickModelMenuModel";

type Chat = Pick<AcpmuxSnapshot, "rows" | "summary" | "isWorking" | "sessionId">;
type Calls = { set: [string, string | null, boolean | undefined][]; defaults: string[]; open: boolean };

let dom: JSDOM | undefined;
let root: Root | undefined;
let show: (chat: Chat) => void;
const scope = globalThis as Record<string, unknown>;
let saved: [string, boolean, unknown][] = [];
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "KeyboardEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  if (dom) await teardownDom(saved, { window: dom.window });
  dom = undefined;
  saved = [];
});

const claude: QuickFamily = {
  id: "claude",
  name: "Claude",
  mark: "claude",
  accountFamily: "claude",
  models: [{ id: "claude-opus", name: "Opus", family: "claude" }],
  more: [],
};
const chat = (over: Partial<Chat> & { turns?: number } = {}): Chat => {
  const { turns = 0, ...rest } = over;
  return {
    rows: [],
    isWorking: false,
    sessionId: "chat-1",
    summary: { sessionId: "chat-1", turnCount: turns },
    ...rest,
  } as Chat;
};

async function openPicker(
  first: Chat,
  options: { fails?: boolean; tasks?: number; workSignedIn?: boolean } = {},
): Promise<Calls> {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { pretendToBeVisual: true });
  saved = KEYS.map((key) => [key, key in scope, scope[key]]);
  for (const key of KEYS) scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
  scope.window = dom.window;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = dom.window.requestAnimationFrame.bind(dom.window);
  scope.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(dom.window);
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  const [{ QuickModelColumns }, { AccountSwitchDialog }, { useAccountSwitchAsk }] = await Promise.all([
    import("./QuickModelColumns"),
    import("./AccountSwitchDialog"),
    import("./accountSwitch"),
  ]);
  const calls: Calls = { set: [], defaults: [], open: false };
  let active = "me";
  function Pane() {
    const [shown, setShown] = useState(first);
    show = setShown;
    const [open, setOpen] = useState(false);
    calls.open = open;
    const trigger = useRef<HTMLButtonElement | null>(null);
    const { ask, confirmSwitch } = useAccountSwitchAsk(shown);
    const accounts = useMemo<ChatAccounts>(
      () => ({
        list: async () => ({
          accounts: [
            { id: "me", name: "Personal", email: "me@example.com", kind: "direct-subscription", signedIn: true },
            {
              id: "work",
              name: "Work",
              email: "work@example.com",
              kind: "direct-subscription",
              ...(options.workSignedIn === undefined ? {} : { signedIn: options.workSignedIn }),
            },
          ],
          active,
          scope: "chat",
          family: "claude",
        }),
        set: async (sessionId, routeId, stopWork) => {
          calls.set.push([sessionId, routeId, stopWork]);
          if (options.fails) throw new Error("route.unavailable");
          active = routeId ?? "";
        },
        setDefault: async (family, routeId) => void calls.defaults.push(`${family}:${routeId}`),
        confirmSwitch,
      }),
      [confirmSwitch],
    );
    return (
      <>
        <QuickModelColumns
          open={open}
          onOpenChange={setOpen}
          trigger={trigger}
          chip={{ "data-menu": "model", label: "Model", title: "Model" }}
          menu={{
            models: [],
            current: "claude-opus",
            onModel() {},
            account: { sessionId: shown.sessionId!, accounts },
            families: {
              list: [claude],
              current: "claude",
              onPick() {},
              onLaunch: () => true,
              stars: { has: () => false, toggle() {} },
            },
          }}
          onMore={() => {}}
        >
          Model
        </QuickModelColumns>
        {ask && <AccountSwitchDialog ask={ask} turn={shown.isWorking} tasks={options.tasks ?? 0} />}
      </>
    );
  }
  const container = document.getElementById("root")!;
  await act(async () => {
    root = createRoot(container);
    root.render(<Pane />);
  });
  await openAccounts();
  return calls;
}

const settle = () => act(async () => void (await new Promise((resolve) => setTimeout(resolve, 20))));
const click = async (node: HTMLElement) => {
  await act(async () => node.click());
  await settle();
};
async function openAccounts() {
  await click(document.querySelector<HTMLElement>("button[data-menu='model']")!);
  await click(document.querySelector<HTMLElement>(".acpmux-cols-profile-bar")!);
}
const workRow = () =>
  [...document.querySelectorAll<HTMLElement>(".acpmux-cols-accounts [role=button]")].find((node) =>
    node.textContent?.includes("work@example.com"),
  )!;
const pickWork = () => click(workRow());
const alertBox = () => document.querySelector<HTMLElement>("[role=alertdialog]");
const points = () => [...alertBox()!.querySelectorAll<HTMLElement>("[data-point]")].map((node) => node.dataset.point);
const press = (id: string) => click(document.querySelector<HTMLElement>(`[data-testid=account-switch-${id}]`)!);

test("a chat with no message switches at once, with no alert, and stops nothing", async () => {
  const calls = await openPicker(chat({ rows: [{ id: "start", kind: "sessionStart" }] as Chat["rows"] }));
  await pickWork();
  expect(alertBox()).toBeNull();
  expect(calls.set).toEqual([["chat-1", "work", undefined]]);
});

test("a started chat asks first; confirming moves the same chat and stops its work", async () => {
  const calls = await openPicker(chat({ turns: 2 }));
  await pickWork();
  expect(calls.set).toEqual([]);
  expect(calls.open).toBe(false);
  expect(alertBox()!.textContent).toContain("Switch to work@example.com?");
  // Idle: no turn to stop; the cache, the work below and the limits are always named.
  expect(points()).toEqual(["work", "cache", "limits"]);
  await press("confirm");
  expect(alertBox()).toBeNull();
  expect(calls.set).toEqual([["chat-1", "work", true]]);
  expect(calls.defaults).toEqual(["claude:work"]);
});

test("a running turn and running subagents are named before the switch", async () => {
  const calls = await openPicker(chat({ isWorking: true }), { tasks: 3 });
  await pickWork();
  expect(points()).toEqual(["turn", "work", "cache", "limits"]);
  expect(alertBox()!.textContent).toContain("3 tasks");
  await press("confirm");
  expect(calls.set).toEqual([["chat-1", "work", true]]);
});

test("cancelling keeps the account: nothing is sent and the picker still marks the old one", async () => {
  const calls = await openPicker(chat({ turns: 1 }));
  await pickWork();
  await press("cancel");
  expect(alertBox()).toBeNull();
  expect(calls.set).toEqual([]);
  expect(calls.defaults).toEqual([]);
  await click(document.querySelector<HTMLElement>("button[data-menu='model']")!);
  expect(document.querySelector(".acpmux-cols-profile-bar")!.textContent).toContain("Personal");
});

test("showing another chat withdraws the alert without switching either", async () => {
  const calls = await openPicker(chat({ turns: 1 }));
  await pickWork();
  await act(async () => show(chat({ turns: 4, sessionId: "chat-2" })));
  await settle();
  expect(alertBox()).toBeNull();
  expect(calls.set).toEqual([]);
});

test("a confirmed switch acpmux refuses opens the picker again with the failure", async () => {
  const calls = await openPicker(chat({ turns: 1 }), { fails: true });
  await pickWork();
  await press("confirm");
  expect(calls.set).toHaveLength(1);
  expect(calls.open).toBe(true);
  expect(document.querySelector(".acpmux-cols-accounts")!.textContent).toContain("Couldn’t switch account");
});

for (const [signedIn, says] of [
  [false, true],
  [undefined, false],
] as const)
  test(`an account whose sign-in reads ${String(signedIn)} ${says ? "says" : "does not say"} it is signed out`, async () => {
    await openPicker(chat(), { ...(signedIn === undefined ? {} : { workSignedIn: signedIn }) });
    expect(workRow().textContent!.includes("Signed out")).toBe(says);
  });
