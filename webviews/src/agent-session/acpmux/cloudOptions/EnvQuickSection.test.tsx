import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { UiProvider } from "../../../ui/UiProvider";
import { settleReact } from "../../../../test/support/domTeardown";
import { translate } from "../i18n";
import { EnvQuickSection } from "./EnvQuickSection";
import { buildQuickDraftPatch, looksSecretEnvName, quickEnvironment, readQuickPaste, withPasted } from "./envQuick";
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

const personal = environment({ env_vars: [{ name: "APP_URL", value: "https://app.internal" }] });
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
        files?: CloudEnvironment["files"];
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
        ...(patch.files !== undefined ? { files: patch.files } : {}),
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

test("a paste sorts plain variables from secret-shaped and invalid names, and builds host-aware secret patches", () => {
  const read = readQuickPaste(
    "# local\nexport NODE_ENV=production\nOPENAI_API_KEY=sk-1\nDATABASE_URL='postgres://db.internal/app'\nBAD.NAME=1\nAPP_URL='https://new.internal'\n",
  );
  expect(read).toEqual({
    set: [
      { name: "NODE_ENV", value: "production" },
      { name: "APP_URL", value: "https://new.internal" },
    ],
    secretPairs: [
      { name: "OPENAI_API_KEY", value: "sk-1" },
      { name: "DATABASE_URL", value: "postgres://db.internal/app" },
    ],
    secret: ["OPENAI_API_KEY", "DATABASE_URL"],
    invalid: ["BAD.NAME"],
  });
  expect(looksSecretEnvName("DATABASE_URL")).toBe(true);
  expect(looksSecretEnvName("REDIS_URL")).toBe(true);
  expect(looksSecretEnvName("STRIPE_KEY")).toBe(true);
  expect(looksSecretEnvName("SENTRY_DSN")).toBe(true);
  expect(looksSecretEnvName("APP_URL")).toBe(false);
  expect(looksSecretEnvName("AUTHOR_NAME")).toBe(false);
  expect(looksSecretEnvName("NODE_ENV")).toBe(false);
  expect(readQuickPaste("just a word")).toBeNull();
  expect(withPasted(personal.env_vars, read!.set)).toEqual([
    { name: "APP_URL", value: "https://new.internal" },
    { name: "NODE_ENV", value: "production" },
  ]);
  // Without host-routed secrets support, credentials fail closed and are never saved hostless.
  expect(buildQuickDraftPatch(environment({}), [{ id: "1", name: "OPENAI_API_KEY", value: "sk-1" }])).toEqual({
    patch: {},
    hasChanges: false,
    invalid: [],
    heldSecrets: ["OPENAI_API_KEY"],
  });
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

test("header shows Environment variables with folder pill and Settings button, and eye in Key/Value row toggles all values", async () => {
  const hq = environment({
    id: "env_hq",
    name: "cmuxterm-hq",
    is_default: false,
    env_vars: [
      { name: "APP_URL", value: "https://app.internal" },
      { name: "APP_ENV", value: "staging" },
    ],
  });
  const { call } = host([personal, hq]);
  const opened: (string | undefined)[] = [];
  const container = await render(call, {}, opened, { cwd: "/Users/cmux/manaflow/cmuxterm-hq" });
  expect(container.querySelector(".cloud-options-envq")?.hasAttribute("data-cmux-sensitive")).toBe(true);
  expect(container.querySelector(".cloud-options-envq-title")?.textContent).toBe(translate("cloudOptions.env.title"));
  expect(container.querySelector(".cloud-options-envq-name")?.textContent).toBe("cmuxterm-hq");
  expect(container.querySelector(".cloud-options-envq-head [data-envq-open-setup]")).not.toBeNull();
  expect(container.querySelector(".cloud-options-envq-cols [data-envq-toggle-all]")).not.toBeNull();
  expect(container.querySelector("[data-envq-vault-note]")).not.toBeNull();
  expect(container.querySelector("[data-envq-save]")).toBeNull();

  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-open-setup]")!.click());
  expect(opened).toEqual(["env_hq"]);

  const valInputs = () => [...container.querySelectorAll<HTMLInputElement>("[data-envq-value]")];
  expect(valInputs().every((input) => input.type === "password")).toBe(true);

  const eye = container.querySelector<HTMLButtonElement>("[data-envq-toggle-all]")!;
  await act(async () => eye.click());
  expect(valInputs().every((input) => input.type === "text")).toBe(true);

  await act(async () => eye.click());
  expect(valInputs().every((input) => input.type === "password")).toBe(true);
});

test("directory switcher defaults to root and saves nested directory .env files without disturbing other files", async () => {
  const monorepo = environment({
    env_vars: [{ name: "ROOT_VAR", value: "1" }],
    files: [
      { path: "README.txt", content: "keep" },
      { path: "packages/api/.env", content: "API_PORT=4000\n" },
    ],
  });
  const { calls, call } = host([monorepo]);
  const container = await render(call);

  expect(container.querySelector("[data-envq-dir='/']")?.getAttribute("aria-selected")).toBe("true");
  expect(rowNames(container)).toEqual(["ROOT_VAR"]);
  expect(container.querySelector("[data-envq-dir='packages/api']")).not.toBeNull();

  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-dir='packages/api']")!.click());
  await settleReact();
  expect(rowNames(container)).toEqual(["API_PORT"]);

  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-dir-add]")!.click());
  const dirInput = container.querySelector<HTMLInputElement>("[data-envq-dir-input]")!;
  await typeInto(dirInput, "./apps/web/");
  await act(async () => {
    dirInput.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  await settleReact();
  expect(container.querySelector("[data-envq-dir='apps/web']")?.getAttribute("aria-selected")).toBe("true");
  expect(rowNames(container)).toEqual([]);

  await paste(blankKey(container), "NEXT_PUBLIC_APP=cmux\n");
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    {
      id: "env_personal",
      patch: {
        files: [
          { path: "README.txt", content: "keep" },
          { path: "packages/api/.env", content: "API_PORT=4000\n" },
          { path: "apps/web/.env", content: "NEXT_PUBLIC_APP=cmux\n" },
        ],
      },
    },
  ]);
});

test("pasting a .env into the blank Key input fills KEY/VALUE rows and auto-saves plain vars and host-pinned secrets", async () => {
  const routed = environment({
    secret_routes: true,
    env_vars: [{ name: "APP_URL", value: "https://app.internal" }],
  });
  const { calls, call, store } = host([routed]);
  const container = await render(call);
  const event = await paste(
    blankKey(container),
    "NODE_ENV=production\nAPP_URL=https://new.internal\nGITHUB_TOKEN=ghp_1\n",
  );
  expect(event.defaultPrevented).toBe(true);
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    {
      id: "env_personal",
      patch: {
        env_vars: [
          { name: "APP_URL", value: "https://new.internal" },
          { name: "NODE_ENV", value: "production" },
        ],
        set_secrets: [
          { name: "GITHUB_TOKEN", value: "ghp_1", hosts: ["api.github.com", "github.com", "uploads.github.com"] },
        ],
      },
    },
  ]);
  expect(store.get("env_personal")!.env_vars.map((v) => v.name)).toEqual(["APP_URL", "NODE_ENV"]);
  expect(rowNames(container)).toEqual(["APP_URL", "NODE_ENV"]);
  expect(container.querySelector("[data-envq-secret='GITHUB_TOKEN']")).not.toBeNull();
  expect(container.querySelector("[data-envq-status='saved']")).not.toBeNull();
});

test("without host-routed secrets support, pasted credentials fail closed and stay out of the save", async () => {
  const { calls, call } = host([personal]);
  const container = await render(call);
  await paste(blankKey(container), "GITHUB_TOKEN=ghp_1\nDATABASE_URL=postgres://u:p@db/app\n");
  expect(calls.some((c) => c.method === "cloud.environment.update")).toBe(false);
  expect(container.querySelector("[data-envq-status='secret']")?.textContent).toContain("GITHUB_TOKEN");
  expect(container.querySelector("[data-envq-status='secret']")?.textContent).toContain("DATABASE_URL");
});

test("typing into the blank row adds a trailing blank row and pressing Enter auto-saves it", async () => {
  const { calls, call } = host([personal]);
  const container = await render(call);
  await typeInto(blankKey(container), "PORT");
  const portVal = container.querySelector<HTMLInputElement>("[data-envq-value='PORT']")!;
  await typeInto(portVal, "3000");
  expect(blankKey(container)).not.toBeNull();

  await act(async () => {
    portVal.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  await settleReact();
  expect(calls.filter((c) => c.method === "cloud.environment.update")).toHaveLength(1);
  expect(rowNames(container)).toEqual(["APP_URL", "PORT"]);
});

test("on a host-routed environment, unknown-host secrets stay out of the save and point to Projects & Setup", async () => {
  const routed = environment({ secret_routes: true });
  const { calls, call } = host([routed]);
  const container = await render(call);
  await paste(blankKey(container), "CUSTOM_API_KEY=secret_1\n");
  expect(calls.some((c) => c.method === "cloud.environment.update")).toBe(false);
  expect(container.querySelector("[data-envq-status='secret']")?.textContent).toContain("CUSTOM_API_KEY");
});

test("targets a folder-matching Cloud environment and selects it on auto-save", async () => {
  const hq = environment({ id: "env_hq", name: "cmuxterm-hq", is_default: false, env_vars: [] });
  const { calls, call } = host([personal, hq]);
  const changes: Partial<CloudOptionsState>[] = [];
  const container = await render(call, {}, [], {
    cwd: "/Users/cmux/manaflow/cmuxterm-hq",
    onChange: (patch) => changes.push(patch),
  });
  expect(container.querySelector("[data-envq-environment='env_hq']")).not.toBeNull();
  await paste(blankKey(container), "APP_ENV=staging\n");
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    { id: "env_hq", patch: { env_vars: [{ name: "APP_ENV", value: "staging" }] } },
  ]);
  expect(changes).toEqual([{ environment: "env_hq" }]);
});

test("removing a variable or secret immediately auto-saves", async () => {
  const withBoth = environment({
    env_vars: [{ name: "APP_URL", value: "https://app.internal" }],
    secrets: [{ name: "STRIPE_KEY", updated_at: "2026-12-01T00:00:00Z" }],
  });
  const { calls, call } = host([withBoth]);
  const container = await render(call);
  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-remove='APP_URL']")!.click());
  await settleReact();
  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-remove-secret='STRIPE_KEY']")!.click());
  await settleReact();
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    { id: "env_personal", patch: { env_vars: [] } },
    { id: "env_personal", patch: { remove_secrets: ["STRIPE_KEY"] } },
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
  expect(container.querySelector("[data-envq-status='failed']")?.textContent).toBe(
    translate("cloudOptions.envQuick.needsClick"),
  );
});

test("with no Cloud environment the panel says where to make one, and offers no inputs", async () => {
  const { call } = host([]);
  const container = await render(call);
  expect(container.querySelector("[data-envq-none]")).not.toBeNull();
  expect(container.querySelector("[data-envq-key='blank']")).toBeNull();
  expect(container.querySelector("[data-envq-open-setup]")).not.toBeNull();
});

test("a locked plan shows read-only rows with no remove buttons", async () => {
  const { call } = host([personal]);
  const container = await render(call, {}, [], { disabled: true });
  expect(rowNames(container)).toEqual(["APP_URL"]);
  expect(container.querySelector("[data-envq-remove]")).toBeNull();
});

test("pasting a TextEdit .env with Unicode line separators into a filled row's value splits all rows and overrides it", async () => {
  const { calls, call } = host([personal]);
  const container = await render(call);
  const existingValue = container.querySelector<HTMLInputElement>("[data-envq-value='APP_URL']")!;
  const event = await paste(existingValue, "AUSTIN=1\nLAWRENCE=cringe\u2028LEO=troll\u2028LUCAS=joker");
  expect(event.defaultPrevented).toBe(true);
  expect(rowNames(container)).toEqual(["AUSTIN", "LAWRENCE", "LEO", "LUCAS"]);
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    {
      id: "env_personal",
      patch: {
        env_vars: [
          { name: "AUSTIN", value: "1" },
          { name: "LAWRENCE", value: "cringe" },
          { name: "LEO", value: "troll" },
          { name: "LUCAS", value: "joker" },
        ],
      },
    },
  ]);
});

test("last blank row shows an add button that appends another blank row", async () => {
  const { call } = host([personal]);
  const container = await render(call);
  const blanksBefore = container.querySelectorAll("[data-envq-blank]").length;
  const addButton = container.querySelector<HTMLButtonElement>("[data-envq-add-row]")!;
  expect(addButton).not.toBeNull();
  await act(async () => addButton.click());
  await settleReact();
  expect(container.querySelectorAll("[data-envq-blank]").length).toBe(blanksBefore + 1);
});

test("double-clicking a nested directory tab renames it and moves its .env file", async () => {
  const monorepo = environment({
    files: [
      { path: "README.txt", content: "keep" },
      { path: "asdasd/.env", content: "APP_PORT=4000\n" },
    ],
  });
  const { calls, call } = host([monorepo]);
  const container = await render(call);
  const tab = container.querySelector<HTMLButtonElement>("[data-envq-dir='asdasd']")!;
  await act(async () => tab.click());
  await settleReact();
  await act(async () => {
    tab.dispatchEvent(new dom!.window.MouseEvent("dblclick", { bubbles: true }));
  });
  await settleReact();
  const renameInput = container.querySelector<HTMLInputElement>("[data-envq-dir-rename='asdasd']")!;
  expect(renameInput.value).toBe("asdasd");
  await typeInto(renameInput, "apps/web");
  await act(async () => {
    renameInput.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }),
    );
  });
  await settleReact();
  expect(container.querySelector("[data-envq-dir='apps/web']")?.getAttribute("aria-selected")).toBe("true");
  expect(container.querySelector("[data-envq-dir='asdasd']")).toBeNull();
  expect(rowNames(container)).toEqual(["APP_PORT"]);
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    {
      id: "env_personal",
      patch: {
        files: [
          { path: "README.txt", content: "keep" },
          { path: "apps/web/.env", content: "APP_PORT=4000\n" },
        ],
      },
    },
  ]);
});
