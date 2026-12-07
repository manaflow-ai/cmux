import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { UiProvider } from "../../../ui/UiProvider";
import { settleReact } from "../../../../test/support/domTeardown";
import { translate } from "../i18n";
import { EnvQuickSection } from "./EnvQuickSection";
import { buildQuickDraftPatch, quickEnvironment, readQuickPaste, withPasted } from "./envQuick";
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

const environment = (over: Partial<CloudEnvironment>): CloudEnvironment => ({
  id: "env_personal",
  scope: "personal",
  name: "Default",
  is_default: true,
  setup_script: null,
  env_vars: [],
  secrets: [],
  network: { mode: "full", package_managers: true, domains: [] },
  created_at: "2026-12-01T00:00:00Z",
  updated_at: "2026-12-01T00:00:00Z",
  updated_by: "user_1",
  ...over,
});

const personal = environment({ env_vars: [{ name: "DATABASE_URL", value: "postgres://db.internal/app" }] });
const team = environment({ id: "env_team", scope: "team", name: "cmux", env_vars: [] });
const other = environment({ id: "env_other", name: "api", is_default: false });

type Call = { method: string; params: Record<string, unknown> };

/// The app as the panel reaches it: the list, and an update that answers the saved environment (or refuses).
function host(environments: CloudEnvironment[], { refuse }: { refuse?: string } = {}) {
  const calls: Call[] = [];
  const store = new Map(environments.map((row) => [row.id, row]));
  const call = async (method: string, params: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "cloud.environment.list") return [...store.values()];
    if (method === "cloud.environment.update") {
      if (refuse) throw Object.assign(new Error(refuse), { code: refuse });
      const id = params.id as string;
      const patch = params.patch as {
        env_vars?: CloudEnvironment["env_vars"];
        set_secrets?: { name: string; value?: string; hosts?: string[] }[];
        remove_secrets?: string[];
      };
      const prev = store.get(id)!;
      const removed = new Set(patch.remove_secrets ?? []);
      const secrets = prev.secrets.filter((s) => !removed.has(s.name));
      for (const added of patch.set_secrets ?? []) {
        if (!secrets.some((s) => s.name === added.name)) {
          secrets.push({
            name: added.name,
            updated_at: "2026-12-07T00:00:00Z",
            ...(added.hosts ? { hosts: added.hosts } : {}),
          });
        }
      }
      const next = {
        ...prev,
        env_vars: patch.env_vars ?? prev.env_vars,
        secrets,
        updated_at: `2026-12-07T00:00:${String(calls.length).padStart(2, "0")}Z`,
      };
      store.set(id, next);
      return next;
    }
    return {};
  };
  return { calls, call, store };
}

async function render(
  call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
  value: CloudOptionsState = {},
  opened: (string | undefined)[] = [],
  options: {
    cwd?: string;
    repo?: string;
    disabled?: boolean;
    onChange?: (patch: Partial<CloudOptionsState>) => void;
  } = {},
) {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <UiProvider container={container}>
        <EnvQuickSection
          value={value}
          onChange={options.onChange ?? (() => undefined)}
          disabled={options.disabled}
          cwd={options.cwd}
          repo={options.repo}
          call={call}
          onOpenSetup={(id) => opened.push(id)}
        />
      </UiProvider>,
    );
  });
  await settleReact();
  return container;
}

async function paste(input: HTMLInputElement, text: string) {
  const event = new dom!.window.Event("paste", { bubbles: true, cancelable: true }) as Event & {
    clipboardData: { getData(type: string): string };
  };
  event.clipboardData = { getData: (type) => (type === "text/plain" ? text : "") };
  await act(async () => {
    input.dispatchEvent(event);
  });
  await settleReact();
  return event;
}

async function typeInto(input: HTMLInputElement, text: string) {
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, text);
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await settleReact();
}

const blankKey = (container: HTMLElement) => container.querySelector<HTMLInputElement>("[data-envq-key='blank']")!;
const saveButton = (container: HTMLElement) => container.querySelector<HTMLButtonElement>("[data-envq-save]")!;
const rowNames = (container: HTMLElement) =>
  [...container.querySelectorAll("[data-envq-row]")].map((row) => row.getAttribute("data-envq-row"));

test("the panel shows the start's environment: its pick, else the folder/repo match, else the team's Default, else the personal one", () => {
  expect(quickEnvironment([personal, team, other], undefined)?.id).toBe("env_team");
  expect(quickEnvironment([personal, other], "auto")?.id).toBe("env_personal");
  expect(quickEnvironment([personal, team, other], "env_other")?.id).toBe("env_other");
  expect(quickEnvironment([personal, team, other], undefined, "/Users/dev/api")?.id).toBe("env_other");
  expect(quickEnvironment([personal, team, other], undefined, undefined, "manaflow-ai/api")?.id).toBe("env_other");
  expect(quickEnvironment([personal, team, other], "env_team", "/Users/dev/api")?.id).toBe("env_team");
  expect(quickEnvironment([personal], "env_gone")?.id).toBe("env_personal");
  expect(quickEnvironment([], undefined)).toBeUndefined();
});

test("a paste sorts plain variables from key-shaped and invalid names, and builds host-aware secret patches", () => {
  const read = readQuickPaste(
    "# local\nexport NODE_ENV=production\nOPENAI_API_KEY=sk-1\nBAD.NAME=1\nDATABASE_URL='postgres://new'\n",
  );
  expect(read).toEqual({
    set: [
      { name: "NODE_ENV", value: "production" },
      { name: "DATABASE_URL", value: "postgres://new" },
    ],
    secretPairs: [{ name: "OPENAI_API_KEY", value: "sk-1" }],
    secret: ["OPENAI_API_KEY"],
    invalid: ["BAD.NAME"],
  });
  expect(readQuickPaste("just a word")).toBeNull();
  expect(withPasted(personal.env_vars, read!.set)).toEqual([
    { name: "DATABASE_URL", value: "postgres://new" },
    { name: "NODE_ENV", value: "production" },
  ]);
  const routed = environment({ secret_routes: true });
  expect(
    buildQuickDraftPatch(routed, [
      { id: "1", name: "OPENAI_API_KEY", value: "sk-1" },
      { id: "2", name: "CUSTOM_SECRET", value: "xyz" },
    ]),
  ).toEqual({
    patch: { set_secrets: [{ name: "OPENAI_API_KEY", value: "sk-1", hosts: ["api.openai.com"] }] },
    hasChanges: true,
    invalid: [],
    heldSecrets: ["CUSTOM_SECRET"],
  });
});

test("header shows the selected folder name without a Vault label, and the global eye button toggles all values", async () => {
  const hq = environment({
    id: "env_hq",
    name: "cmuxterm-hq",
    is_default: false,
    env_vars: [
      { name: "DATABASE_URL", value: "postgres://db.internal/app" },
      { name: "APP_ENV", value: "staging" },
    ],
  });
  const { call } = host([personal, hq]);
  const container = await render(call, {}, [], { cwd: "/Users/cmux/manaflow/cmuxterm-hq" });
  expect(container.querySelector(".cloud-options-envq-name")?.textContent).toBe("cmuxterm-hq");
  expect(container.querySelector("[data-envq-vault]")).toBeNull();

  const valInputs = () => [...container.querySelectorAll<HTMLInputElement>("[data-envq-value]")];
  expect(valInputs().every((input) => input.type === "password")).toBe(true);

  const eye = container.querySelector<HTMLButtonElement>("[data-envq-toggle-all]")!;
  await act(async () => eye.click());
  expect(valInputs().every((input) => input.type === "text")).toBe(true);

  await act(async () => eye.click());
  expect(valInputs().every((input) => input.type === "password")).toBe(true);
});

test("pasting a .env into the blank Key input fills KEY/VALUE rows and Save persists both plain vars and secrets", async () => {
  const { calls, call, store } = host([personal]);
  const container = await render(call);
  const event = await paste(
    blankKey(container),
    "NODE_ENV=production\nDATABASE_URL=postgres://new\nGITHUB_TOKEN=ghp_1\n",
  );
  expect(event.defaultPrevented).toBe(true);
  expect(rowNames(container)).toEqual(["DATABASE_URL", "NODE_ENV", "GITHUB_TOKEN"]);
  expect(container.querySelector<HTMLInputElement>("[data-envq-value='NODE_ENV']")!.type).toBe("password");
  expect(container.querySelector<HTMLInputElement>("[data-envq-value='GITHUB_TOKEN']")!.type).toBe("password");
  // Not saved yet until Save is clicked (Vercel flow).
  expect(calls.some((c) => c.method === "cloud.environment.update")).toBe(false);
  expect(saveButton(container).disabled).toBe(false);

  await act(async () => saveButton(container).click());
  await settleReact();
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    {
      id: "env_personal",
      patch: {
        env_vars: [
          { name: "DATABASE_URL", value: "postgres://new" },
          { name: "NODE_ENV", value: "production" },
        ],
        set_secrets: [{ name: "GITHUB_TOKEN", value: "ghp_1" }],
      },
    },
  ]);
  expect(store.get("env_personal")!.env_vars.map((v) => v.name)).toEqual(["DATABASE_URL", "NODE_ENV"]);
  expect(container.querySelector("[data-envq-secret='GITHUB_TOKEN']")).not.toBeNull();
  expect(container.querySelector("[data-envq-status='saved']")).not.toBeNull();
});

test("typing into the blank row adds a new trailing blank row and Save persists it", async () => {
  const { calls, call } = host([personal]);
  const container = await render(call);
  await typeInto(blankKey(container), "PORT");
  const portVal = container.querySelector<HTMLInputElement>("[data-envq-value='PORT']")!;
  await typeInto(portVal, "3000");
  // A fresh trailing blank row is ready below it.
  expect(blankKey(container)).not.toBeNull();

  await act(async () => saveButton(container).click());
  await settleReact();
  expect(calls.filter((c) => c.method === "cloud.environment.update")).toHaveLength(1);
  expect(rowNames(container)).toEqual(["DATABASE_URL", "PORT"]);
});

test("on a host-routed environment, unknown-host secrets stay out of the save and point to Projects & Setup", async () => {
  const routed = environment({ secret_routes: true });
  const { calls, call } = host([routed]);
  const container = await render(call);
  await paste(blankKey(container), "CUSTOM_API_KEY=secret_1\n");
  // Save has no valid routed changes; clicking Save or checking draft leaves unknown secret out.
  expect(saveButton(container).disabled).toBe(true);
  expect(calls.some((c) => c.method === "cloud.environment.update")).toBe(false);
});

test("targets a folder-matching Cloud environment and selects it on Save", async () => {
  const hq = environment({ id: "env_hq", name: "cmuxterm-hq", is_default: false, env_vars: [] });
  const { calls, call } = host([personal, hq]);
  const changes: Partial<CloudOptionsState>[] = [];
  const container = await render(call, {}, [], {
    cwd: "/Users/cmux/manaflow/cmuxterm-hq",
    onChange: (patch) => changes.push(patch),
  });
  expect(container.querySelector("[data-envq-environment='env_hq']")).not.toBeNull();
  await paste(blankKey(container), "APP_ENV=staging\n");
  await act(async () => saveButton(container).click());
  await settleReact();
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    { id: "env_hq", patch: { env_vars: [{ name: "APP_ENV", value: "staging" }] } },
  ]);
  expect(changes).toEqual([{ environment: "env_hq" }]);
});

test("removing a variable or secret and clicking Save updates the environment", async () => {
  const withBoth = environment({
    env_vars: [{ name: "DATABASE_URL", value: "postgres://db.internal/app" }],
    secrets: [{ name: "STRIPE_KEY", updated_at: "2026-12-01T00:00:00Z" }],
  });
  const { calls, call } = host([withBoth]);
  const container = await render(call);
  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-remove='DATABASE_URL']")!.click());
  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-remove-secret='STRIPE_KEY']")!.click());
  await act(async () => saveButton(container).click());
  await settleReact();
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    { id: "env_personal", patch: { env_vars: [], remove_secrets: ["STRIPE_KEY"] } },
  ]);
  expect(rowNames(container)).toEqual([]);
  expect(container.querySelector("[data-envq-secret='STRIPE_KEY']")).toBeNull();
});

test("inputs keep keys from menu typeahead, while Escape and Tab pass through", async () => {
  const { call } = host([personal]);
  const container = await render(call);
  const heard: string[] = [];
  dom!.window.document.addEventListener("keydown", (event) => heard.push(event.key));
  for (const key of ["a", "Escape", "Tab"])
    blankKey(container).dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true }));
  expect(heard).toEqual(["Escape", "Tab"]);
});

test("a save refused for want of the person's gesture shows the gesture message", async () => {
  const { call } = host([personal], { refuse: "transport.gesture_required" });
  const container = await render(call);
  await paste(blankKey(container), "NODE_ENV=production\n");
  await act(async () => saveButton(container).click());
  await settleReact();
  expect(container.querySelector("[data-envq-status='failed']")?.textContent).toBe(
    translate("cloudOptions.envQuick.needsClick"),
  );
});

test("with no Cloud environment the panel says where to make one, and offers no inputs or Save", async () => {
  const { call } = host([]);
  const container = await render(call);
  expect(container.querySelector("[data-envq-none]")).not.toBeNull();
  expect(container.querySelector("[data-envq-key='blank']")).toBeNull();
  expect(saveButton(container)).toBeNull();
  expect(container.querySelector("[data-envq-open-setup]")).not.toBeNull();
});

test("a locked plan shows read-only rows with no Save or remove buttons", async () => {
  const { call } = host([personal]);
  const container = await render(call, {}, [], { disabled: true });
  expect(rowNames(container)).toEqual(["DATABASE_URL"]);
  expect(saveButton(container)).toBeNull();
  expect(container.querySelector("[data-envq-remove]")).toBeNull();
});
