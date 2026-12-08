import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { createStrings } from "../shared/i18n";
import type { PageClient } from "../shared/pageClient";
import { AddDeviceSheetPage } from "./AddDeviceSheetPage";
import { AddDeviceOps, type AddDeviceSnapshot } from "./types";
import table from "./generated/strings.json";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const values = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Element: win.Element,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.PointerEvent,
    FocusEvent: win.FocusEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(values)) {
    saved.set(key, scope[key]);
    scope[key] = value;
  }
  return win.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function makeClient(initial: AddDeviceSnapshot) {
  let state = initial;
  const calls: Array<{ op: string; params: unknown }> = [];
  const listeners: Array<() => void> = [];

  const client: PageClient = {
    async call<R>(op: string, params: unknown): Promise<R> {
      calls.push({ op, params });
      if (op === AddDeviceOps.state) return state as R;
      if (op === AddDeviceOps.navigate) {
        const next = (params as { screen?: AddDeviceSnapshot["screen"] }).screen ?? "home";
        state = {
          ...state,
          screen: next,
          canGoBackFromPair: next === "pair" ? true : state.canGoBackFromPair,
        };
        listeners.forEach((fn) => fn());
        return null as R;
      }
      if (op === AddDeviceOps.copy) return { ok: true } as R;
      if (op === AddDeviceOps.ready) return null as R;
      if (op === AddDeviceOps.inviteConfirm) {
        state = {
          ...state,
          invite: { kind: "paired", machineName: "mac-studio" },
        };
        listeners.forEach((fn) => fn());
        return { ok: true } as R;
      }
      return null as R;
    },
    async subscribe(_stream, onEvent) {
      const fn = () => onEvent({} as never, 1);
      listeners.push(fn);
      return () => {
        const idx = listeners.indexOf(fn);
        if (idx >= 0) listeners.splice(idx, 1);
      };
    },
    handle() {
      return () => undefined;
    },
  };

  return { client, calls };
}

const baseHome: AddDeviceSnapshot = {
  screen: "home",
  canGoBackFromPair: false,
  offersInvite: true,
  signedOutCommand: "curl -fsSL https://cmux.com/install.sh | sh",
  platform: "macOrLinux",
  platformCommand: "curl -fsSL https://cmux.com/install.sh | sh",
  candidatesLoading: false,
  candidatesUnavailable: false,
  hosts: [],
  canInstallTailscale: false,
  invite: {
    kind: "showing",
    code: "WV86Z-7CVTT",
    line: "cmux pair WV86Z-7CVTT",
    installLine: "(d=$(mktemp -d) && sh install.sh) && cmux pair WV86Z-7CVTT",
    qrDataUrl: "data:image/png;base64,iVBORw0KGgo=",
    expiresAtMs: Date.now() + 597_000,
  },
};

function findButton(container: HTMLElement, text: string): HTMLButtonElement {
  const buttons = [...container.querySelectorAll("button")];
  const match = buttons.find((b) => (b.textContent ?? "").includes(text));
  if (!match) throw new Error(`Button containing "${text}" not found`);
  return match;
}

test("transitions from Add a Device to Command-First Pair Another Machine without status dot", async () => {
  const container = installDom();
  const { client, calls } = makeClient(baseHome);
  root = createRoot(container);
  await act(async () => {
    root!.render(<AddDeviceSheetPage client={client} />);
  });

  await act(async () => {
    findButton(container, "Pair Another Machine").click();
  });

  expect(container.textContent).toContain("cmux pair WV86Z-7CVTT");
  expect(container.textContent).toContain("Waiting for machine…");
  expect(container.querySelector(".status-dot")).toBeNull();

  await act(async () => {
    findButton(container, "Install").click();
  });
  expect(container.textContent).toContain("sh install.sh");

  expect(container.querySelector('img[alt="Pairing QR code"]')).toBeNull();
  await act(async () => {
    findButton(container, "Code & QR").click();
  });
  expect(container.querySelector('img[alt="Pairing QR code"]')).not.toBeNull();

  await act(async () => {
    findButton(container, "Copy").click();
  });
  expect(calls.some((c) => c.op === AddDeviceOps.copy)).toBe(true);
});

test("Confirm machine transitions to Machine paired with checkmark icon", async () => {
  const container = installDom();
  const { client } = makeClient({
    ...baseHome,
    screen: "pair",
    invite: {
      kind: "review",
      machineName: "mac-studio",
      facts: "macOS 26.2 · 1.0.0 · United States",
      words: ["cedar", "lantern", "harbor", "quartz"],
      canApprove: true,
      runChief: false,
    },
  });
  root = createRoot(container);
  await act(async () => {
    root!.render(<AddDeviceSheetPage client={client} />);
  });

  expect(container.textContent).toContain("Confirm machine");
  expect(container.textContent).toContain("cedar");
  expect(container.textContent).toContain("quartz");

  await act(async () => {
    findButton(container, "Confirm").click();
  });

  expect(container.textContent).toContain("Machine paired");
  expect(container.querySelector('[data-icon="status.check"]')).not.toBeNull();
});

// With the app in Japanese the sheet read "Add a Device", "Other ways" and its rows in English: every
// string was a literal in this file and none reached a catalog.
test("the sheet draws its words in the app's language", async () => {
  const container = installDom();
  const { client } = makeClient(baseHome);
  root = createRoot(container);
  await act(async () => {
    root!.render(<AddDeviceSheetPage client={client} strings={createStrings(table, ["ja"])} />);
  });
  expect(container.textContent).toContain("デバイスを追加");
  expect(container.textContent).toContain("その他の方法");
  expect(container.textContent).toContain("SSH で接続");
  expect(container.textContent).not.toContain("Add a Device");
  expect(container.querySelector('button[aria-label="ダイアログを閉じる"]')).not.toBeNull();
});
