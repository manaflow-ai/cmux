// The Cloud options menu: teams to pick from, sizes gated by the plan (past its largest: disabled, with the plan's
// Upgrade), and the account's snapshots read when it opens.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { currentCloudPlan, refreshCloudMachines, setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import type { CloudPlanView } from "../cloudPlans";
import { translate } from "../i18n";
import { settleReact } from "../../../../test/support/domTeardown";
import { CloudOptionsMenu } from "./CloudOptionsMenu";
import { publishHostDefaultSize, resetCloudDefaultSizeForTest } from "./defaultSize";
import { resetCloudEnvironmentCacheForTest } from "./envQuick";
import type { CloudOptionsState } from "./types";
import { setLinkScheme } from "../links";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  const cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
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
    requestAnimationFrame,
    cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  root = undefined;
  setCloudTeamsForTest([]);
  setCloudPlanForTest();
  resetCloudDefaultSizeForTest();
  resetCloudEnvironmentCacheForTest();
  await new Promise((resolve) => setTimeout(resolve, 0));
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

async function openMenu(
  value: CloudOptionsState = {},
  plan: CloudPlanView = { state: "active", id: "next_plus", maxSize: "md" },
  listReply?: unknown,
  { noApp = false }: { noApp?: boolean } = {},
) {
  const container = installDom();
  setCloudTeamsForTest([
    { id: "team_00000000000000000000", name: "Personal", personal: true, active: true },
    { id: "acme", name: "Acme", personal: false, active: false },
  ]);
  setCloudPlanForTest(plan);
  const patches: Partial<CloudOptionsState>[] = [];
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const call = async (method: string, params: Record<string, unknown>) => {
    calls.push({ method, params });
    if (noApp && method === "action.run") throw new Error("native.not_connected");
    if (method === "cloudMachine.list" && listReply !== undefined) return listReply;
    if (method === "cloud.environment.list") return ENVIRONMENTS;
    if (method === "cloud.snapshot.list")
      return { snapshots: [{ id: "snap_1", name: "nightly", createdAt: "2026-11-30T00:00:00Z" }] };
    return {};
  };
  await act(async () => {
    root = createRoot(container);
    root.render(<CloudOptionsMenu value={value} onChange={(patch) => patches.push(patch)} call={call} />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='cloudOptions']")!.click());
  await settle();
  await settle();
  return { container, patches, calls };
}

async function ensureMenuOpen() {
  if (document.querySelector('[role="menu"]') === null) {
    await act(async () => document.querySelector<HTMLButtonElement>("button[data-menu='cloudOptions']")!.click());
    await settle();
    await settle();
  }
}

async function openSubmenu(label: string) {
  await ensureMenuOpen();
  const trigger = [...document.querySelectorAll<HTMLElement>('[role="menuitem"]')].find((el) =>
    el.textContent?.includes(label),
  )!;
  await act(async () => trigger.click());
  await settle();
  await settle();
}

const radioRows = () => [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')];
const menuItems = () => [...document.querySelectorAll<HTMLElement>('[role="menuitem"], [role="menuitemradio"]')];
const sizeRow = (size: string) => menuItems().find((row) => row.querySelector(`[data-cloud-size='${size}']`))!;

// cmux#75258 (Austin, 2026-12-05): the sliders trigger read "AUSTIN" (a picked team) beside its icon, after
// cmux#74552's icon-only fix never landed. It is the icon only in every state: nothing picked, a size, a team, a
// snapshot, all of them, and the plan lock. What is overridden is in its accessible name and tooltip, never drawn.
// A snapshot's name is known once the Snapshot submenu has listed them, so those states open it and check again.
const triggerStates: {
  name: string;
  value: CloudOptionsState;
  plan?: CloudPlanView;
  summary?: string;
}[] = [
  { name: "nothing picked", value: {} },
  { name: "a size", value: { size: "sm" }, summary: "S" },
  { name: "a team", value: { team: "acme" }, summary: "Acme" },
  { name: "team and size", value: { team: "acme", size: "md" }, summary: "Acme · M" },
  {
    name: "no Cloud plan (locked)",
    value: { team: "acme", size: "md" },
    plan: { state: "none", id: null, maxSize: null },
    summary: "Acme · M",
  },
];
for (const state of triggerStates)
  test(`the trigger draws no text beside its icon: ${state.name}`, async () => {
    const { container } = await openMenu(state.value, state.plan);
    const trigger = () => container.querySelector<HTMLElement>("button[data-menu='cloudOptions']")!;
    expect(trigger().textContent?.trim()).toBe("");
    // Only the sliders icon and, when locked, the lock: no text span of any kind.
    for (const child of trigger().children)
      expect(["acpmux-cloud-options-icon", "acpmux-cloud-options-lock"]).toContain(child.className);
    expect(trigger().querySelector(".acpmux-cloud-options-icon")).not.toBeNull();
    const label = translate("cloudOptions.label");
    const name = state.summary ? `${label}: ${state.summary}` : label;
    expect(trigger().getAttribute("aria-label")).toBe(name);
    expect(trigger().getAttribute("title")).toBe(name);
  });

test("sizes past the plan's largest show lock pills and open that plan's upgrade on click", async () => {
  const { calls } = await openMenu();
  await openSubmenu(translate("cloudOptions.size"));
  expect(sizeRow("md").getAttribute("aria-disabled")).not.toBe("true");
  expect(sizeRow("md").querySelector("[data-plan-lock]")).toBeNull();
  for (const size of ["lg", "xl", "2xl"]) {
    const row = sizeRow(size);
    expect(row.querySelector("[data-locked]")).not.toBeNull();
    expect(row.querySelector("[data-plan-lock] svg")).not.toBeNull();
  }
  expect(sizeRow("lg").textContent).toContain("Pro");
  expect(sizeRow("xl").textContent).toContain("Max");
  expect(sizeRow("2xl").textContent).toContain("Max");
  expect(sizeRow("2xl").getAttribute("aria-disabled")).not.toBe("true");
  await act(async () => sizeRow("lg").click());
  expect(calls).toContainEqual({ method: "cloud.plan.subscribe", params: { plan: "next_pro" } });
  await openSubmenu(translate("cloudOptions.size"));
  await act(async () => sizeRow("2xl").click());
  expect(calls).toContainEqual({ method: "cloud.plan.subscribe", params: { plan: "next_max" } });
});

test("picking a team and a size sends each as a patch; the active team clears the pick", async () => {
  const { patches } = await openMenu({ team: "acme" });
  await openSubmenu(translate("cloudOptions.team"));
  const personal = radioRows().find((row) => row.querySelector("[data-cloud-team='team_00000000000000000000']"))!;
  await act(async () => personal.click());
  await settle();

  await openSubmenu(translate("cloudOptions.size"));
  await act(async () => sizeRow("md").click());
  await settle();

  expect(patches).toEqual([{ team: undefined }, { size: "md" }]);
});

test("picking the default's row clears the size pick", async () => {
  const { patches } = await openMenu({ size: "md" });
  await openSubmenu(translate("cloudOptions.size"));
  const defaultRow = radioRows().find((row) => row.querySelector("[data-cloud-size-default]"))!;
  await act(async () => defaultRow.click());
  await settle();
  expect(patches).toEqual([{ size: undefined }]);
});

test("no Cloud plan locks the trigger: a lock on it, sizes show lock pills, Team still pickable, and cmux NEXT Plus's Upgrade first", async () => {
  const { container, patches, calls } = await openMenu({}, { state: "none", id: null, maxSize: null });
  expect(container.querySelector("[data-plan-locked] [data-plan-lock='next_plus'] svg")).not.toBeNull();
  const subscribe = document.querySelector<HTMLElement>("[data-value='cloudOptions.subscribe']")!;
  expect(subscribe.textContent).toBe(translate("cloudStart.sizeLocked.upgrade", { plan: "cmux NEXT Plus" }));

  // A user on a free team who also belongs to a paid team can still switch teams directly.
  await openSubmenu(translate("cloudOptions.team"));
  const acme = radioRows().find((row) => row.textContent?.includes("Acme"))!;
  expect(acme.getAttribute("aria-disabled")).not.toBe("true");
  await act(async () => acme.click());
  await settle();
  expect(patches).toEqual([{ team: "acme" }]);

  // Reopen and verify Machine size rows carry lock pills and trigger upgrade.
  await openSubmenu(translate("cloudOptions.size"));
  for (const size of ["sm", "md", "lg"]) {
    const row = sizeRow(size);
    expect(row.querySelector("[data-locked]")).not.toBeNull();
    expect(row.querySelector("[data-plan-lock] svg")).not.toBeNull();
  }
  await act(async () => sizeRow("sm").click());
  expect(calls).toContainEqual({ method: "cloud.plan.subscribe", params: { plan: "next_plus" } });
});

test("an unread plan never locks the trigger", async () => {
  const { container } = await openMenu({}, { state: "unknown", id: null, maxSize: null });
  expect(container.querySelector("[data-plan-locked]")).toBeNull();
  expect(document.querySelector("[data-value='cloudOptions.subscribe']")).toBeNull();
  await openSubmenu(translate("cloudOptions.size"));
  expect(sizeRow("2xl").querySelector("[data-locked]")).toBeNull();
});

test("switching teams clears a picked snapshot, and the menu replaces Snapshot with direct Projects & Setup section links", async () => {
  const { patches } = await openMenu({ team: "acme", snapshot: "snap_1" });
  expect(document.querySelector("[data-value='cloudOptions.script']")).not.toBeNull();
  expect(document.querySelector("[data-value='cloudOptions.secrets']")).not.toBeNull();
  expect(document.querySelector("[data-value='cloudOptions.network']")).not.toBeNull();

  await openSubmenu(translate("cloudOptions.team"));
  const personal = radioRows().find((row) => row.querySelector("[data-cloud-team='team_00000000000000000000']"))!;
  await act(async () => personal.click());
  expect(patches).toEqual([{ team: undefined, snapshot: undefined }]);
});

async function clickCapturingLinks(target: () => HTMLElement): Promise<string[]> {
  const clicked: string[] = [];
  const origClick = dom!.window.HTMLAnchorElement.prototype.click;
  dom!.window.HTMLAnchorElement.prototype.click = function click(this: HTMLAnchorElement) {
    clicked.push(this.href);
  };
  try {
    await act(async () => target().click());
    await settle();
  } finally {
    dom!.window.HTMLAnchorElement.prototype.click = origClick;
  }
  return clicked;
}

const ENVIRONMENTS = [
  {
    id: "env_default",
    scope: "personal",
    name: "Default",
    is_default: true,
    setup_script: null,
    env_vars: [{ name: "DATABASE_URL", value: "postgres://db.internal/app" }],
    secrets: [],
    network: { mode: "full", package_managers: true, domains: [] },
    created_at: "2026-12-01T00:00:00Z",
    updated_at: "2026-12-01T00:00:00Z",
    updated_by: "user_1",
  },
];

test("Environment variables opens Settings > Environments directly on the chat's environment variables section", async () => {
  const { calls } = await openMenu();
  const envRow = document.querySelector<HTMLElement>("[data-value='cloudOptions.env']")!;
  expect(envRow).not.toBeNull();
  expect(document.querySelector("[data-cloud-options-section='envQuick']")).toBeNull();
  const clicked = await clickCapturingLinks(() => envRow);
  expect(calls.filter((c) => c.method === "action.run").map((c) => c.params)).toEqual([
    { id: "openSettings", section: "projects", environment: "env_default-variables" },
  ]);
  expect(clicked).toEqual([]);
});

test("the picked team can configure its environments when the active team has no Cloud plan", async () => {
  const { calls, container } = await openMenu({ team: "acme" }, { state: "none", id: null, maxSize: null });
  expect(container.querySelector("[data-plan-locked]")).toBeNull();
  expect(calls).toContainEqual({ method: "cloud.environment.list", params: { team: "acme" } });
  await clickCapturingLinks(() => document.querySelector<HTMLElement>("[data-value='cloudOptions.env']")!);
  expect(calls).toContainEqual({
    method: "action.run",
    params: {
      id: "openSettings",
      section: "projects",
      team: "acme",
      environment: "env_default-variables",
    },
  });
});

for (const [valueAttr, suffix] of [
  ["cloudOptions.script", "script"],
  ["cloudOptions.secrets", "secrets"],
] as const) {
  test(`${suffix} jumps directly to its Environments subpage section`, async () => {
    const { calls } = await openMenu();
    await clickCapturingLinks(() => document.querySelector<HTMLElement>(`[data-value='${valueAttr}']`)!);
    expect(calls.filter((c) => c.method === "action.run").map((c) => c.params)).toEqual([
      { id: "openSettings", section: "projects", environment: `env_default-${suffix}` },
    ]);
  });
}

test("Network access row toggles full vs limited internet across its full width without closing the menu", async () => {
  const { calls } = await openMenu();
  const row = () => document.querySelector<HTMLElement>("[data-value='cloudOptions.network']")!;
  const toggle = () => row().querySelector<HTMLElement>("[data-cloud-options-network-toggle]")!;
  expect(row()).not.toBeNull();
  expect(toggle().hasAttribute("data-checked")).toBe(true);
  await act(async () => row().click());
  await settle();
  expect(toggle().hasAttribute("data-checked")).toBe(false);
  expect(calls).toContainEqual({
    method: "cloud.environment.update",
    params: {
      id: "env_default",
      patch: { network: { mode: "limited", package_managers: true, domains: [] } },
    },
  });
  expect(calls.filter((c) => c.method === "action.run")).toEqual([]);
  // Menu stays open so the user can toggle back without reopening.
  expect(document.querySelector('[role="menu"]')).not.toBeNull();
  await act(async () => row().click());
  await settle();
  expect(toggle().hasAttribute("data-checked")).toBe(true);
  expect(calls.at(-1)).toEqual({
    method: "cloud.environment.update",
    params: {
      id: "env_default",
      patch: { network: { mode: "full", package_managers: true, domains: [] } },
    },
  });
});

test("selecting an unconfigured folder after opening with No folder deep-links to that folder, never stale Default", async () => {
  const container = installDom();
  setCloudTeamsForTest([{ id: "team_0", name: "Personal", personal: true, active: true }]);
  setCloudPlanForTest({ state: "active", id: "next_plus", maxSize: "md" });
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const call = async (method: string, params: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "cloud.environment.list") return ENVIRONMENTS;
    return {};
  };
  await act(async () => {
    root = createRoot(container);
    root.render(<CloudOptionsMenu value={{}} onChange={() => undefined} call={call} />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='cloudOptions']")!.click());
  await settle();
  await settle();
  // First click with No folder targets env_default.
  await clickCapturingLinks(() => document.querySelector<HTMLElement>("[data-value='cloudOptions.env']")!);
  expect(calls.filter((c) => c.method === "action.run").at(-1)?.params).toEqual({
    id: "openSettings",
    section: "projects",
    environment: "env_default-variables",
  });

  // Now the user picks a folder that has no Cloud environment saved yet and clicks Setup script.
  await act(async () => {
    root!.render(
      <CloudOptionsMenu value={{}} cwd="/Users/austin/manaflow/new-app" onChange={() => undefined} call={call} />,
    );
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='cloudOptions']")!.click());
  await settle();
  await settle();
  await clickCapturingLinks(() => document.querySelector<HTMLElement>("[data-value='cloudOptions.script']")!);
  expect(calls.filter((c) => c.method === "action.run").at(-1)?.params).toEqual({
    id: "openSettings",
    section: "projects",
    environment: "project__new-app-script",
  });
});

test("clicking Environment variables before cloud.environment.list resolves still opens Settings synchronously on the first click", async () => {
  const container = installDom();
  setCloudTeamsForTest([{ id: "team_0", name: "Personal", personal: true, active: true }]);
  setCloudPlanForTest({ state: "active", id: "next_plus", maxSize: "md" });
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const pendingList = Promise.withResolvers<unknown>();
  const call = (method: string, params: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "cloud.environment.list") return pendingList.promise;
    return Promise.resolve({});
  };
  await act(async () => {
    root = createRoot(container);
    root.render(
      <CloudOptionsMenu value={{}} cwd="/Users/austin/manaflow/cmuxterm-hq" onChange={() => undefined} call={call} />,
    );
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='cloudOptions']")!.click());
  await act(async () => document.querySelector<HTMLElement>("[data-value='cloudOptions.env']")!.click());
  // Synchronous inside the click gesture, even while cloud.environment.list is still pending.
  expect(calls.filter((c) => c.method === "action.run").map((c) => c.params)).toEqual([
    { id: "openSettings", section: "projects", environment: "project__cmuxterm-hq-variables" },
  ]);
  await act(async () => {
    pendingList.resolve(ENVIRONMENTS);
    await Promise.resolve();
  });
});

test("with no app, Environment variables falls back to a Settings link in the build's own scheme", async () => {
  // A dev build answers only cmux-dev-<tag>://; a cmux:// link opened another installed cmux, or nothing.
  setLinkScheme("cmux-dev-envmaster");
  try {
    await openMenu(undefined, undefined, undefined, { noApp: true });
    const clicked = await clickCapturingLinks(() =>
      document.querySelector<HTMLElement>("[data-value='cloudOptions.env']")!,
    );
    expect(clicked).toEqual(["cmux-dev-envmaster://settings/projects/env_default-variables"]);
  } finally {
    setLinkScheme(undefined);
  }
});

// https://github.com/manaflow-ai/cmux/issues/76080 (Austin): a separate Default row above the sizes never said which
// size it was. The default (Settings' Default Machine Size) is tagged on its own row, checked while nothing is picked,
// and Change default size… opens that setting.
const defaultTagged = () =>
  radioRows()
    .filter((row) => row.querySelector("[data-cloud-size-default]"))
    .map((row) => row.querySelector("[data-cloud-size]")!.getAttribute("data-cloud-size"));

test("the default is tagged on its own size row and checked while nothing is picked, with no separate Default row", async () => {
  await openMenu();
  const sizeTrigger = () =>
    [...document.querySelectorAll<HTMLElement>('[role="menuitem"]')].find((el) =>
      el.textContent?.includes(translate("cloudOptions.size")),
    )!;
  // Auto: the warm spare's 2 CPU / 4 GB, named on the Machine size row too.
  expect(sizeTrigger().textContent).toContain("2 CPU / 4 GB");
  await openSubmenu(translate("cloudOptions.size"));
  expect(radioRows().map((row) => row.querySelector("[data-cloud-size]")?.getAttribute("data-cloud-size"))).toEqual([
    "sm",
    "md",
  ]);
  expect(defaultTagged()).toEqual(["sm"]);
  expect(sizeRow("sm").textContent).toContain(translate("cloudOptions.sizeDefault"));
  expect(sizeRow("sm").getAttribute("aria-checked")).toBe("true");
});

test("Settings' Default Machine Size moves the tag to its row", async () => {
  publishHostDefaultSize("md");
  await openMenu();
  await openSubmenu(translate("cloudOptions.size"));
  expect(defaultTagged()).toEqual(["md"]);
  expect(sizeRow("md").getAttribute("aria-checked")).toBe("true");
  expect(sizeRow("sm").getAttribute("aria-checked")).not.toBe("true");
});

test("Change default size… is one short row whatever is picked, and opens Settings' Default Machine Size", async () => {
  const { calls } = await openMenu({ size: "md" });
  await openSubmenu(translate("cloudOptions.size"));
  const change = () => document.querySelector<HTMLElement>("[data-value='cloudOptions.sizeChangeDefault']")!;
  expect(change().textContent).toBe(translate("cloudOptions.sizeChangeDefault"));
  // No row names the picked size or the team (it widened the submenu, Austin 2026-12-07).
  expect(document.querySelector("[data-value='cloudOptions.sizeMakeDefault']")).toBeNull();
  const clicked: string[] = [];
  const origClick = dom!.window.HTMLAnchorElement.prototype.click;
  dom!.window.HTMLAnchorElement.prototype.click = function click(this: HTMLAnchorElement) {
    clicked.push(this.href);
  };
  try {
    await act(async () => change().click());
  } finally {
    dom!.window.HTMLAnchorElement.prototype.click = origClick;
  }
  expect(calls.filter((c) => c.method === "action.run").map((c) => c.params)).toEqual([
    { id: "openSettings", section: "machineSize" },
  ]);
  expect(clicked).toEqual([]);
});

test("with nothing picked Change default size… still shows", async () => {
  await openMenu();
  await openSubmenu(translate("cloudOptions.size"));
  expect(document.querySelector("[data-value='cloudOptions.sizeChangeDefault']")).not.toBeNull();
});

// https://github.com/manaflow-ai/cmux/issues/76080 (Austin): the Max lock badges showed only some of the time. A
// signed-in list reply whose plan read failed (`unknown`) replaced the plan the page had read, and `unknown` locks
// nothing; and a menu opened before any plan was read waited for the next background read.
const proPlan = { state: "active", id: "next_pro", max_size: "lg" };
const listReply = (plan: unknown) => ({
  signedIn: true,
  loaded: true,
  machines: [],
  team: { id: "team_00000000000000000000", name: "Personal", personal: true },
  teams: [
    { id: "team_00000000000000000000", name: "Personal", personal: true },
    { id: "acme", name: "Acme", personal: false },
  ],
  plan,
});
const expectMaxLocks = () => {
  for (const size of ["xl", "2xl"]) {
    expect(sizeRow(size).querySelector("[data-locked]")).not.toBeNull();
    expect(sizeRow(size).querySelector("[data-plan-lock='next_max']")?.textContent).toBe("Max");
  }
  expect(sizeRow("lg").querySelector("[data-locked]")).toBeNull();
};

test("a later read that cannot say the plan keeps the plan's Max locks", async () => {
  await openMenu({}, { state: "unknown", id: null, maxSize: null }, listReply(proPlan));
  expect(currentCloudPlan()).toEqual({ state: "active", id: "next_pro", maxSize: "lg" });
  // The app's next answer has no plan (its plan read failed): the page keeps Pro, so the locks stay.
  await act(async () => refreshCloudMachines(async () => listReply({ state: "unknown", id: null, max_size: null })));
  expect(currentCloudPlan()).toEqual({ state: "active", id: "next_pro", maxSize: "lg" });
  await openSubmenu(translate("cloudOptions.size"));
  expectMaxLocks();
  // A signed-out answer still drops it.
  await act(async () => refreshCloudMachines(async () => ({ signedIn: false, loaded: false, machines: [] })));
  expect(currentCloudPlan().state).toBe("unknown");
});

test("opening the menu before the plan was read reads it, and the Max locks show in that menu", async () => {
  const { calls } = await openMenu({}, { state: "unknown", id: null, maxSize: null }, listReply(proPlan));
  expect(calls.filter((entry) => entry.method === "cloudMachine.list")).toEqual([
    { method: "cloudMachine.list", params: {} },
  ]);
  await openSubmenu(translate("cloudOptions.size"));
  expectMaxLocks();
});

test("opening the menu with the plan known reads nothing more", async () => {
  const { calls } = await openMenu({}, { state: "active", id: "next_pro", maxSize: "lg" }, listReply(proPlan));
  expect(calls.some((entry) => entry.method === "cloudMachine.list")).toBe(false);
  await openSubmenu(translate("cloudOptions.size"));
  expectMaxLocks();
});

test("MCP servers submenu is hidden in Cloud options while other sections stay visible", async () => {
  await openMenu();
  const labels = menuItems().map((el) => el.textContent ?? "");
  expect(labels.some((text) => text.includes(translate("cloudOptions.env.title")))).toBe(true);
  expect(labels.some((text) => text.includes(translate("cloudOptions.mcp.title")))).toBe(false);
});
