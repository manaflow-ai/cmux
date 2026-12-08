import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { UiProvider } from "../../../ui/UiProvider";
import { settleReact } from "../../../../test/support/domTeardown";
import { translate } from "../i18n";
import { EnvQuickSection } from "./EnvQuickSection";
import { quickEnvironment, readQuickPaste, withPasted } from "./envQuick";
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
      const patch = params.patch as { env_vars: CloudEnvironment["env_vars"] };
      const next = { ...store.get(id)!, env_vars: patch.env_vars };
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
) {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <UiProvider container={container}>
        <EnvQuickSection value={value} onChange={() => undefined} call={call} onOpenSetup={(id) => opened.push(id)} />
      </UiProvider>,
    );
  });
  await settleReact();
  return container;
}

/// A paste as the clipboard event carries it, with its line breaks.
async function paste(field: HTMLInputElement, text: string) {
  const event = new dom!.window.Event("paste", { bubbles: true, cancelable: true }) as Event & {
    clipboardData: { getData(type: string): string };
  };
  event.clipboardData = { getData: (type) => (type === "text/plain" ? text : "") };
  await act(async () => {
    field.dispatchEvent(event);
  });
  await settleReact();
  return event;
}

const field = (container: HTMLElement) => container.querySelector<HTMLInputElement>("[data-envq-field]")!;
const rowNames = (container: HTMLElement) =>
  [...container.querySelectorAll("[data-envq-row]")].map((row) => row.getAttribute("data-envq-row"));

test("the panel shows the start's environment: its pick, else the team's Default, else the personal one", () => {
  expect(quickEnvironment([personal, team, other], undefined)?.id).toBe("env_team");
  expect(quickEnvironment([personal, other], "auto")?.id).toBe("env_personal");
  expect(quickEnvironment([personal, team, other], "env_other")?.id).toBe("env_other");
  // A pick the account no longer has falls back to the Default, as the start does.
  expect(quickEnvironment([personal], "env_gone")?.id).toBe("env_personal");
  expect(quickEnvironment([], undefined)).toBeUndefined();
});

test("a paste sorts plain variables from key-shaped and invalid names, and replaces a name in place", () => {
  const read = readQuickPaste(
    "# local\nexport NODE_ENV=production\nOPENAI_API_KEY=sk-1\nBAD.NAME=1\nDATABASE_URL='postgres://new'\n",
  );
  expect(read).toEqual({
    set: [
      { name: "NODE_ENV", value: "production" },
      { name: "DATABASE_URL", value: "postgres://new" },
    ],
    secret: ["OPENAI_API_KEY"],
    invalid: ["BAD.NAME"],
  });
  expect(readQuickPaste("just a word")).toBeNull();
  expect(withPasted(personal.env_vars, read!.set)).toEqual([
    { name: "DATABASE_URL", value: "postgres://new" },
    { name: "NODE_ENV", value: "production" },
  ]);
});

test("values are masked until shown, and a Vault label says where they live", async () => {
  const { call } = host([personal]);
  const container = await render(call);
  expect(container.querySelector("[data-envq-vault]")?.textContent).toContain(translate("cloudOptions.envQuick.vault"));
  const row = container.querySelector<HTMLElement>("[data-envq-row='DATABASE_URL']")!;
  expect(row.textContent).not.toContain("postgres://");
  expect(row.querySelector("[data-envq-masked]")).not.toBeNull();
  await act(async () => row.querySelector<HTMLButtonElement>("[data-envq-reveal]")!.click());
  expect(row.textContent).toContain("postgres://db.internal/app");
  await act(async () => row.querySelector<HTMLButtonElement>("[data-envq-reveal]")!.click());
  expect(row.textContent).not.toContain("postgres://");
});

test("the paste field is a password field: nothing typed or pasted is drawn", async () => {
  const { call } = host([personal]);
  const container = await render(call);
  expect(field(container).type).toBe("password");
});

test("a pasted .env saves its plain variables to the environment at once and lists them masked", async () => {
  const { calls, call, store } = host([personal]);
  const container = await render(call);
  const event = await paste(field(container), "NODE_ENV=production\nDATABASE_URL=postgres://new\n");
  expect(event.defaultPrevented).toBe(true);
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    {
      id: "env_personal",
      patch: {
        env_vars: [
          { name: "DATABASE_URL", value: "postgres://new" },
          { name: "NODE_ENV", value: "production" },
        ],
      },
    },
  ]);
  expect(store.get("env_personal")!.env_vars.map((v) => v.name)).toEqual(["DATABASE_URL", "NODE_ENV"]);
  expect(rowNames(container)).toEqual(["DATABASE_URL", "NODE_ENV"]);
  expect(container.textContent).not.toContain("production");
  expect(container.querySelector("[data-envq-status='saved']")).not.toBeNull();
  expect(field(container).value).toBe("");
});

test("a key-shaped name is never saved as a plain variable: the panel says to make it a secret", async () => {
  const { calls, call } = host([personal]);
  const container = await render(call);
  await paste(field(container), "GITHUB_TOKEN=ghp_1\n");
  expect(calls.some((c) => c.method === "cloud.environment.update")).toBe(false);
  expect(container.querySelector("[data-envq-status='secret']")?.textContent).toContain("GITHUB_TOKEN");
  expect(container.textContent).not.toContain("ghp_1");
});

test("typing KEY=value and Return saves it; Return on anything else says what to type", async () => {
  const { calls, call } = host([personal]);
  const container = await render(call);
  const input = field(container);
  const type = async (text: string) => {
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
      setter.call(input, text);
      input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await act(async () => {
      input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
    await settleReact();
  };
  await type("PORT");
  expect(container.querySelector("[data-envq-status='typed']")).not.toBeNull();
  await type("PORT=3000");
  expect(calls.filter((c) => c.method === "cloud.environment.update")).toHaveLength(1);
  expect(rowNames(container)).toEqual(["DATABASE_URL", "PORT"]);
});

test("the field keeps its keys from the menu's typeahead, but passes Escape and Tab on", async () => {
  const { call } = host([personal]);
  const container = await render(call);
  const heard: string[] = [];
  // The menu listens above the pane root; React stops the native event there for a key the field keeps.
  dom!.window.document.addEventListener("keydown", (event) => heard.push(event.key));
  for (const key of ["a", "Escape", "Tab"])
    field(container).dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true }));
  expect(heard).toEqual(["Escape", "Tab"]);
});

test("removing a variable saves the environment without it", async () => {
  const { calls, call } = host([personal]);
  const container = await render(call);
  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-remove='DATABASE_URL']")!.click());
  await settleReact();
  expect(calls.filter((c) => c.method === "cloud.environment.update").map((c) => c.params)).toEqual([
    { id: "env_personal", patch: { env_vars: [] } },
  ]);
  expect(rowNames(container)).toEqual([]);
  expect(container.querySelector("[data-envq-empty]")).not.toBeNull();
});

test("a save the app refuses for want of the person's own gesture says so, and lists nothing new", async () => {
  const { call } = host([personal], { refuse: "transport.gesture_required" });
  const container = await render(call);
  await paste(field(container), "NODE_ENV=production\n");
  expect(container.querySelector("[data-envq-status='failed']")?.textContent).toBe(
    translate("cloudOptions.envQuick.needsClick"),
  );
  expect(rowNames(container)).toEqual(["DATABASE_URL"]);
});

test("secrets are listed by name only, and Open Projects & Setup names the environment shown", async () => {
  const withSecret = environment({ secrets: [{ name: "STRIPE_KEY", updated_at: "2026-12-01T00:00:00Z" }] });
  const { call } = host([withSecret]);
  const opened: (string | undefined)[] = [];
  const container = await render(call, {}, opened);
  expect(container.querySelector("[data-envq-secret='STRIPE_KEY']")).not.toBeNull();
  await act(async () => container.querySelector<HTMLButtonElement>("[data-envq-open-setup]")!.click());
  expect(opened).toEqual(["env_personal"]);
});

test("with no Cloud environment the panel says where to make one, and offers no paste field", async () => {
  const { call } = host([]);
  const container = await render(call);
  expect(container.querySelector("[data-envq-none]")).not.toBeNull();
  expect(container.querySelector("[data-envq-field]")).toBeNull();
  expect(container.querySelector("[data-envq-open-setup]")).not.toBeNull();
});

test("a locked plan shows the variables but no paste field or remove", async () => {
  const container = installDom();
  const { call } = host([personal]);
  await act(async () => {
    root = createRoot(container);
    root.render(
      <UiProvider container={container}>
        <EnvQuickSection value={{}} onChange={() => undefined} disabled call={call} />
      </UiProvider>,
    );
  });
  await settleReact();
  expect(rowNames(container)).toEqual(["DATABASE_URL"]);
  expect(container.querySelector("[data-envq-field]")).toBeNull();
  expect(container.querySelector("[data-envq-remove]")).toBeNull();
});
