import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { UiProvider } from "../../../ui/UiProvider";
import { settleReact } from "../../../../test/support/domTeardown";
import { EnvVarsSection } from "./EnvVarsSection";
import type { CloudOptionsState } from "./types";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "getComputedStyle",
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
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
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

const api: CloudEnvironment = {
  id: "env_api",
  scope: "personal",
  name: "api",
  is_default: false,
  setup_script: null,
  env_vars: [{ name: "API_URL", value: "http://api" }],
  secrets: [],
  network: { mode: "full", package_managers: true, domains: [] },
  created_at: "",
  updated_at: "",
  updated_by: "",
};

async function render(
  container: HTMLElement,
  value: CloudOptionsState,
  onChange: (patch: Partial<CloudOptionsState>) => void,
) {
  const post = async (method: string) => {
    if (method === "cloud.folderEnv.read")
      return {
        files: [".env"],
        variables: [
          { name: "STRIPE_KEY", file: ".env", secret: true },
          { name: "PORT", file: ".env", secret: false },
        ],
      };
    throw new Error(method);
  };
  await act(async () => {
    root = createRoot(container);
    root.render(
      <UiProvider container={container}>
        <EnvVarsSection value={value} onChange={onChange} cwd="/repo" environments={[api]} post={post} />
      </UiProvider>,
    );
  });
  await act(async () => {});
}

test("shows folder names and dependency environments, and picks without values", async () => {
  const container = installDom();
  const patches: Partial<CloudOptionsState>[] = [];
  await render(container, {}, (patch) => patches.push(patch));

  expect([...container.querySelectorAll("code")].map((node) => node.textContent)).toEqual(["STRIPE_KEY", "PORT"]);
  expect(container.textContent).toContain("api");
  expect(container.textContent).toContain("API_URL");
  // The environment selector offers Auto and the account's environments, and Edit environment stays enabled on Auto.
  const select = container.querySelector("select")!;
  expect([...select.options].map((o) => o.value)).toEqual(["auto", "env_api"]);
  const editButton = container.querySelector<HTMLButtonElement>("button")!;
  expect(editButton.disabled).toBe(false);

  const switches = [...container.querySelectorAll<HTMLElement>('[role="switch"]')];
  // Secret-shaped folder vars (STRIPE_KEY) route to Vault Secrets editor instead of a plaintext switch;
  // only plain folder var (PORT) and the dependency environment have switches.
  expect(container.querySelector("[data-folder-secret='STRIPE_KEY']")).not.toBeNull();
  expect(switches.length).toBe(2);
  await act(async () => switches[0]!.click());
  expect(patches.at(-1)).toEqual({
    envVars: [{ name: "PORT", scope: "folder", secretRef: "folder:.env#PORT" }],
  });
  await act(async () => switches[1]!.click());
  expect(patches.at(-1)).toEqual({
    envVars: [{ name: "API_URL", value: "http://api", scope: "dependency", secretRef: "env:env_api" }],
  });
});
