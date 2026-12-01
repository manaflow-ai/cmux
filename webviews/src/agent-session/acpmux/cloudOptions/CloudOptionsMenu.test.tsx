// The Cloud options menu: one row per group with its value, each group in its own submenu: teams to pick from,
// sizes gated by the plan (past its largest: disabled, with the plan's Upgrade), and the account's snapshots read
// when the Snapshot submenu opens.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import type { CloudPlanView } from "../cloudPlans";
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

/** The menu's group rows (one per group, each opening its submenu), by name. */
const groupRows = () =>
  [...document.querySelectorAll<HTMLElement>(".acpmux-cloud-options-group")].map(
    (row) => row.querySelector(".acpmux-menu-label")?.textContent ?? "",
  );

/** Opens one group's submenu (team, size, snapshot, environment, mcp) and answers the radio rows it shows. */
async function openGroup(name: string): Promise<HTMLElement[]> {
  await act(async () => document.querySelector<HTMLElement>(`.acpmux-cloud-options-${name}`)!.click());
  await settle();
  await settle();
  return [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')];
}

/** Opens the menu again when a pick closed it. */
async function reopen(container: HTMLElement) {
  if (document.querySelector(".acpmux-cloud-options-group")) return;
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='cloudOptions']")!.click());
  await settle();
  await settle();
}

const sizeRow = (rows: HTMLElement[], size: string) =>
  rows.find((row) => row.querySelector(`[data-cloud-size='${size}']`))!;

test("the chip reads Cloud options until something is picked, then names it", async () => {
  const { container } = await openMenu({ team: "acme", size: "md" });
  expect(container.querySelector("[data-menu='cloudOptions']")?.textContent).toContain("Acme · M");
});

test("the menu is one row per group with what it is set to, never a group's own choices", async () => {
  await openMenu({ team: "acme", size: "md" });
  expect(groupRows()).toEqual([
    translate("cloudOptions.team"),
    translate("cloudOptions.size"),
    translate("cloudOptions.snapshot"),
    translate("cloudOptions.env.title"),
    translate("cloudOptions.mcp.title"),
  ]);
  const values = [...document.querySelectorAll(".acpmux-cloud-options-value")].map((node) => node.textContent);
  expect(values).toEqual(["Acme", "M", translate("cloudOptions.snapshotNone"), translate("composer.auto")]);
  expect(document.querySelectorAll('[role="menuitemradio"]').length).toBe(0);
});

test("sizes past the plan's largest are disabled, and the section offers the plan that includes them", async () => {
  const { calls } = await openMenu();
  const rows = await openGroup("size");
  expect(sizeRow(rows, "md").getAttribute("aria-disabled")).not.toBe("true");
  for (const size of ["lg", "xl", "2xl"]) expect(sizeRow(rows, size).getAttribute("aria-disabled")).toBe("true");
  const upgrade = document.querySelector<HTMLElement>("[data-value='cloudOptions.upgrade']")!;
  expect(upgrade.textContent).toBe(translate("cloudStart.sizeLocked.upgrade", { plan: "cmux NEXT Pro" }));
  await act(async () => upgrade.click());
  expect(calls).toContainEqual({ method: "cloud.plan.subscribe", params: { plan: "next_pro" } });
});

test("picking a team, a size and a snapshot sends each as a patch; the active team clears the pick", async () => {
  const { container, patches, calls } = await openMenu({ team: "acme" });
  const teams = await openGroup("team");
  const team = (id: string) => teams.find((row) => row.querySelector(`[data-cloud-team='${id}']`))!;
  await act(async () => team("team_00000000000000000000").click());
  await reopen(container);
  await act(async () => sizeRow(await openGroup("size"), "sm").click());
  await reopen(container);
  // The snapshots are read when their submenu opens.
  expect(calls.some((entry) => entry.method === "cloud.snapshot.list")).toBe(false);
  const snapshots = await openGroup("snapshot");
  expect(calls.some((entry) => entry.method === "cloud.snapshot.list")).toBe(true);
  const snapshot = snapshots.find((row) => row.querySelector("[data-cloud-snapshot='snap_1']"))!;
  expect(snapshot.textContent).toContain("nightly");
  await act(async () => snapshot.click());
  expect(patches).toEqual([{ team: undefined }, { size: "sm" }, { snapshot: "snap_1" }]);
  expect(calls).toContainEqual({ method: "cloud.spare.warm", params: { size: "sm" } });
});

test("picking Default or a locked size does not trigger cloud.spare.warm", async () => {
  const { container, calls } = await openMenu({ size: "sm" });
  const defaultRow = (await openGroup("size")).find((row) =>
    row.textContent?.includes(translate("cloudOptions.sizeDefault")),
  )!;
  await act(async () => defaultRow.click());
  await reopen(container);
  const lg = sizeRow(await openGroup("size"), "lg");
  expect(lg.isConnected).toBe(true);
  await act(async () => lg.click());
  expect(calls.filter((entry) => entry.method === "cloud.spare.warm")).toEqual([]);
});

test("no Cloud plan locks the chip: a lock on it, sizes read-only, Team still pickable, and cmux NEXT Plus's Upgrade first", async () => {
  const { container, patches, calls } = await openMenu({}, { state: "none", id: null, maxSize: null });
  expect(container.querySelector("[data-plan-locked] [data-plan-lock='next_plus'] svg")).not.toBeNull();
  const rows = await openGroup("size");
  for (const size of ["sm", "md", "lg"]) {
    const row = sizeRow(rows, size);
    expect(row.getAttribute("aria-disabled")).toBe("true");
    expect(row.querySelector("[data-plan-lock] svg")).not.toBeNull();
  }
  expect(sizeRow(rows, "lg").textContent).toContain(translate("cloudOptions.planNeeded", { plan: "cmux NEXT Pro" }));
  await act(async () => sizeRow(rows, "sm").click());
  expect(patches).toEqual([]);
  // A user on a free team who also belongs to a paid team can still switch teams directly.
  await reopen(container);
  const acme = (await openGroup("team")).find((row) => row.textContent?.includes("Acme"))!;
  expect(acme.getAttribute("aria-disabled")).not.toBe("true");
  await act(async () => acme.click());
  expect(patches).toEqual([{ team: "acme" }]);
  await reopen(container);
  const subscribe = document.querySelector<HTMLElement>("[data-value='cloudOptions.subscribe']")!;
  expect(subscribe.textContent).toBe(translate("cloudStart.sizeLocked.upgrade", { plan: "cmux NEXT Plus" }));
  await act(async () => subscribe.click());
  expect(calls).toContainEqual({ method: "cloud.plan.subscribe", params: { plan: "next_plus" } });
});

test("an unread plan never locks the chip", async () => {
  const { container } = await openMenu({}, { state: "unknown", id: null, maxSize: null });
  expect(container.querySelector("[data-plan-locked]")).toBeNull();
  const rows = await openGroup("size");
  expect(sizeRow(rows, "2xl").getAttribute("aria-disabled")).not.toBe("true");
  expect(document.querySelector("[data-value='cloudOptions.subscribe']")).toBeNull();
});
