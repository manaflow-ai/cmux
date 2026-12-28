import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { UiProvider } from "../../../ui/UiProvider";
import { settleReact } from "../../../../test/support/domTeardown";
import { EnvQuickSection } from "./EnvQuickSection";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function setupDom() {
  dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const entries: [string, unknown][] = [
    ["window", win],
    ["document", win.document],
    ["navigator", win.navigator],
    ["Node", win.Node],
    ["Element", win.Element],
    ["HTMLElement", win.HTMLElement],
    ["HTMLInputElement", win.HTMLInputElement],
    ["Event", win.Event],
    ["MouseEvent", win.MouseEvent],
    ["KeyboardEvent", win.KeyboardEvent],
    ["IS_REACT_ACT_ENVIRONMENT", true],
  ];
  for (const [k, v] of entries) {
    saved.set(k, scope[k]);
    scope[k] = v;
  }
}

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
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

const baseEnv: CloudEnvironment = {
  id: "env_personal",
  scope: "personal",
  name: "Default",
  is_default: true,
  setup_script: null,
  env_vars: [{ name: "APP_URL", value: "https://app.internal" }],
  secrets: [],
  files: [{ path: "api/.env", content: "" }],
  network: { mode: "full", package_managers: true, domains: [] },
  created_at: "2026-12-01T00:00:00Z",
  updated_at: "2026-12-01T00:00:00Z",
  updated_by: "user_1",
};

describe("EnvQuickSection keyboard guards", () => {
  test("directory add and rename inputs ignore IME, defaultPrevented, and modified Escape/Enter while stopping IME bubble", async () => {
    setupDom();
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const call = async (method: string, params: Record<string, unknown>) => {
      calls.push({ method, params });
      if (method === "cloud.environment.list") return [baseEnv];
      if (method === "cloud.environment.update") return baseEnv;
      return {};
    };
    let parentEscapes = 0;
    const host = document.getElementById("root")!;

    root = createRoot(host);
    await act(async () => {
      root!.render(
        <UiProvider container={host}>
          {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- bubble-phase test probe */}
          <section
            onKeyDown={(event) => {
              if (event.key === "Escape") parentEscapes += 1;
            }}
          >
            <EnvQuickSection value={{}} call={call} onChange={() => {}} />
          </section>
        </UiProvider>,
      );
    });

    // Open add-directory input
    const addBtn = host.querySelector<HTMLButtonElement>(".cloud-options-envq-dir-add");
    expect(addBtn).not.toBeNull();
    await act(async () => {
      addBtn!.click();
    });
    const addInput = host.querySelector<HTMLInputElement>("[data-envq-dir-input]");
    expect(addInput).not.toBeNull();

    await act(async () => {
      for (const key of ["Escape", "Enter"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        addInput!.dispatchEvent(prevented);
        addInput!.dispatchEvent(keyEvent(key, { isComposing: true }));
        addInput!.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        addInput!.dispatchEvent(keyEvent(key, { metaKey: true }));
        addInput!.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        addInput!.dispatchEvent(keyEvent(key, { altKey: true }));
        addInput!.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
    });
    // Still adding directory (neither cancelled nor confirmed) and IME Escape never leaked to parent.
    expect(host.querySelector("[data-envq-dir-input]")).not.toBeNull();

    // Plain Escape cancels add-directory input cleanly.
    const plainEsc = keyEvent("Escape");
    await act(async () => {
      addInput!.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(host.querySelector("[data-envq-dir-input]")).toBeNull();

    // Open rename-directory input on "api" tab via double-click
    const apiTab = host.querySelector<HTMLButtonElement>('[data-envq-dir="api"]');
    expect(apiTab).not.toBeNull();
    await act(async () => {
      apiTab!.dispatchEvent(new window.MouseEvent("dblclick", { bubbles: true, cancelable: true }));
    });
    const renameInput = host.querySelector<HTMLInputElement>('[data-envq-dir-rename="api"]');
    expect(renameInput).not.toBeNull();

    const escapesBeforeIme = parentEscapes;
    await act(async () => {
      renameInput!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      renameInput!.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      renameInput!.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      renameInput!.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(parentEscapes).toBe(escapesBeforeIme);
    expect(host.querySelector('[data-envq-dir-rename="api"]')).not.toBeNull();

    // Plain Escape cancels rename cleanly.
    await act(async () => {
      renameInput!.dispatchEvent(keyEvent("Escape"));
    });
    expect(host.querySelector('[data-envq-dir-rename="api"]')).toBeNull();
  });
});
