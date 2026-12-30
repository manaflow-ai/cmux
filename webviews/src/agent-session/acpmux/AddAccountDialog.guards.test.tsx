// l10n-allow-file: test fixture account labels, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { AddAccountPanel } from "./AddAccountDialog";
import type { LoginOpened, NewChatAccount } from "./chatAccounts";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

test("AddAccountPanel drops late add() and logIn() completions after unmount", async () => {
  let resolveAdd!: () => void;
  let addedCalls = 0;
  let closedCalls = 0;

  await act(async () =>
    root!.render(
      <AddAccountPanel
        family="claude"
        existing={[]}
        add={(_account: NewChatAccount) =>
          new Promise<void>((resolve) => {
            resolveAdd = resolve;
          })
        }
        onAdded={() => {
          addedCalls += 1;
        }}
        onClose={() => {
          closedCalls += 1;
        }}
      />,
    ),
  );

  const form = container.querySelector<HTMLFormElement>("form.acpmux-add-account-form")!;
  await act(async () => {
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await act(async () => {
    root!.unmount();
  });

  await act(async () => {
    resolveAdd();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(addedCalls).toBe(0);

  // Now verify logIn() completion after unmount does not call onClose().
  let resolveLogin!: (value: LoginOpened) => void;
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <AddAccountPanel
        family="gemini"
        existing={[]}
        add={async () => {}}
        logIn={() =>
          new Promise<LoginOpened>((resolve) => {
            resolveLogin = resolve;
          })
        }
        onAdded={() => {
          addedCalls += 1;
        }}
        onClose={() => {
          closedCalls += 1;
        }}
      />,
    ),
  );
  const form2 = container.querySelector<HTMLFormElement>("form.acpmux-add-account-form")!;
  await act(async () => {
    form2.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await act(async () => {
    root!.unmount();
  });

  await act(async () => {
    resolveLogin("opened");
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(closedCalls).toBe(0);
});
