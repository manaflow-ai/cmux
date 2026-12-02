// The Cloud options menu: teams to pick from, sizes gated by the plan (past its largest: disabled, with the plan's
// Upgrade), and the account's snapshots read when it opens.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { setCloudDefaultSizeForTest, setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import type { CloudPlanView } from "../cloudPlans";
import { cloudDefaultSizeFromReply } from "../cloudPlans";
import { translate } from "../i18n";
import { settleReact } from "../../../../test/support/domTeardown";
import { CloudOptionsMenu } from "./CloudOptionsMenu";
import type { CloudOptionsState } from "./types";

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
  setCloudDefaultSizeForTest();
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

test("the trigger shows the picked summary when something is overridden", async () => {
  const { container } = await openMenu({ team: "acme", size: "md" });
  expect(container.querySelector("[data-menu='cloudOptions']")?.textContent).toContain("Acme · M");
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

test("picking a team, a size and a snapshot sends each as a patch; the active team clears the pick", async () => {
  const { patches, calls } = await openMenu({ team: "acme" });
  await openSubmenu(translate("cloudOptions.team"));
  const personal = radioRows().find((row) => row.querySelector("[data-cloud-team='team_00000000000000000000']"))!;
  await act(async () => personal.click());
  await settle();

  await openSubmenu(translate("cloudOptions.size"));
  await act(async () => sizeRow("sm").click());
  await settle();

  await openSubmenu(translate("cloudOptions.snapshot"));
  expect(calls.some((entry) => entry.method === "cloud.snapshot.list")).toBe(true);
  const snapshot = radioRows().find((row) => row.querySelector("[data-cloud-snapshot='snap_1']"))!;
  expect(snapshot.textContent).toContain("nightly");
  await act(async () => snapshot.click());

  expect(patches).toEqual([{ team: undefined }, { size: "sm" }, { snapshot: "snap_1" }]);
  expect(calls).toContainEqual({ method: "cloud.spare.warm", params: { size: "sm" } });
});

test("the size a Default pick stands for is named on the Default row and tagged on its own row, whatever is picked", async () => {
  // Nothing from the app yet: the chat size.
  expect(cloudDefaultSizeFromReply({})).toBe("sm");
  expect(cloudDefaultSizeFromReply({ default_size: "huge" })).toBe("sm");
  expect(cloudDefaultSizeFromReply({ default_size: "lg" })).toBe("lg");

  setCloudDefaultSizeForTest("md");
  await openMenu({ size: "sm" }, { state: "active", id: "next_max", maxSize: "xl" });
  await openSubmenu(translate("cloudOptions.size"));
  const defaultRow = radioRows()[0]!;
  expect(defaultRow.querySelector("[data-cloud-default-spec='md']")?.textContent).toBe("4 CPU / 8 GB");
  // The picked row is checked; the default's own row carries the tag, and only it.
  expect(sizeRow("sm").getAttribute("aria-checked")).toBe("true");
  expect(sizeRow("md").querySelector("[data-cloud-default]")?.textContent).toBe(translate("cloudOptions.sizeDefault"));
  expect(document.querySelectorAll("[data-cloud-default]").length).toBe(1);
});

test("a default size the plan locks keeps its Default tag beside the lock pill", async () => {
  setCloudDefaultSizeForTest("lg");
  await openMenu({}, { state: "active", id: "next_plus", maxSize: "md" });
  await openSubmenu(translate("cloudOptions.size"));
  expect(sizeRow("lg").querySelector("[data-locked]")).not.toBeNull();
  expect(sizeRow("lg").querySelector("[data-cloud-default]")?.textContent).toBe(translate("cloudOptions.sizeDefault"));
  expect(sizeRow("lg").querySelector("[data-plan-lock] svg")).not.toBeNull();
});

test("picking Default or a locked size does not trigger cloud.spare.warm", async () => {
  const { calls } = await openMenu({ size: "sm" });
  await openSubmenu(translate("cloudOptions.size"));
  const defaultRow = radioRows().find((row) => row.textContent?.includes(translate("cloudOptions.sizeDefault")))!;
  await act(async () => defaultRow.click());
  await settle();

  await openSubmenu(translate("cloudOptions.size"));
  await act(async () => sizeRow("lg").click());
  expect(calls.filter((entry) => entry.method === "cloud.spare.warm")).toEqual([]);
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

test("switching teams clears a picked snapshot, and snapshot list scopes to the selected team with setup/settings links", async () => {
  const { patches, calls } = await openMenu({ team: "acme", snapshot: "snap_1" });
  await openSubmenu(translate("cloudOptions.snapshot"));
  expect(calls).toContainEqual({ method: "cloud.snapshot.list", params: { team: "acme" } });
  expect(document.querySelector("[data-value='cloudOptions.snapshotSetup']")).not.toBeNull();
  expect(document.querySelector("[data-value='cloudOptions.snapshotSettings']")).not.toBeNull();

  await openSubmenu(translate("cloudOptions.team"));
  const personal = radioRows().find((row) => row.querySelector("[data-cloud-team='team_00000000000000000000']"))!;
  await act(async () => personal.click());
  expect(patches).toEqual([{ team: undefined, snapshot: undefined }]);
});

test("Environment variables links directly to Settings > Cloud > Cloud Environments", async () => {
  await openMenu();
  const envRow = document.querySelector<HTMLElement>("[data-value='cloudOptions.env']")!;
  expect(envRow).not.toBeNull();
  expect(envRow.getAttribute("aria-haspopup")).toBeNull();
  const clicked: string[] = [];
  const origClick = dom!.window.HTMLAnchorElement.prototype.click;
  dom!.window.HTMLAnchorElement.prototype.click = function click(this: HTMLAnchorElement) {
    clicked.push(this.href);
  };
  try {
    await act(async () => envRow.click());
  } finally {
    dom!.window.HTMLAnchorElement.prototype.click = origClick;
  }
  expect(clicked).toEqual(["cmux://settings/cloud/cloudEnvironments"]);
});
