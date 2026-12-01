// The Cloud options menu: teams to pick from, sizes gated by the plan (past its largest: disabled, with the plan's
// Upgrade), and the account's snapshots read when it opens.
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
  const rows = [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')];
  return { container, rows, patches, calls };
}

const sizeRow = (rows: HTMLElement[], size: string) =>
  rows.find((row) => row.querySelector(`[data-cloud-size='${size}']`))!;

test("the chip reads Cloud options until something is picked, then names it", async () => {
  const { container } = await openMenu({ team: "acme", size: "md" });
  expect(container.querySelector("[data-menu='cloudOptions']")?.textContent).toContain("Acme · M");
});

test("sizes past the plan's largest are disabled, and the section offers the plan that includes them", async () => {
  const { rows, calls } = await openMenu();
  expect(sizeRow(rows, "md").getAttribute("aria-disabled")).not.toBe("true");
  for (const size of ["lg", "xl", "2xl"]) expect(sizeRow(rows, size).getAttribute("aria-disabled")).toBe("true");
  const upgrade = document.querySelector<HTMLElement>("[data-value='cloudOptions.upgrade']")!;
  expect(upgrade.textContent).toBe(translate("cloudStart.sizeLocked.upgrade", { plan: "cmux NEXT Pro" }));
  await act(async () => upgrade.click());
  expect(calls).toContainEqual({ method: "cloud.plan.subscribe", params: { plan: "next_pro" } });
});

test("picking a team, a size and a snapshot sends each as a patch; the active team clears the pick", async () => {
  const { rows, patches, calls } = await openMenu({ team: "acme" });
  expect(calls.some((entry) => entry.method === "cloud.snapshot.list")).toBe(true);
  const team = (id: string) => rows.find((row) => row.querySelector(`[data-cloud-team='${id}']`))!;
  await act(async () => team("team_00000000000000000000").click());
  await act(async () => sizeRow(rows, "sm").click());
  const snapshot = [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')].find((row) =>
    row.querySelector("[data-cloud-snapshot='snap_1']"),
  )!;
  expect(snapshot.textContent).toContain("nightly");
  await act(async () => snapshot.click());
  expect(patches).toEqual([{ team: undefined }, { size: "sm" }, { snapshot: "snap_1" }]);
  expect(calls).toContainEqual({ method: "cloud.spare.warm", params: { size: "sm" } });
});

test("picking Default or a locked size does not trigger cloud.spare.warm", async () => {
  const { rows, calls } = await openMenu({ size: "sm" });
  const defaultRow = rows.find((row) => row.textContent?.includes(translate("cloudOptions.sizeDefault")))!;
  await act(async () => defaultRow.click());
  await act(async () => sizeRow(rows, "lg").click());
  expect(calls.filter((entry) => entry.method === "cloud.spare.warm")).toEqual([]);
});

test("no Cloud plan locks the chip: a lock on it, sizes read-only, Team still pickable, and cmux NEXT Plus's Upgrade first", async () => {
  const { container, rows, patches, calls } = await openMenu({}, { state: "none", id: null, maxSize: null });
  expect(container.querySelector("[data-plan-locked] [data-plan-lock='next_plus'] svg")).not.toBeNull();
  for (const size of ["sm", "md", "lg"]) {
    const row = sizeRow(rows, size);
    expect(row.getAttribute("aria-disabled")).toBe("true");
    expect(row.querySelector("[data-plan-lock] svg")).not.toBeNull();
  }
  expect(sizeRow(rows, "lg").textContent).toContain(translate("cloudOptions.planNeeded", { plan: "cmux NEXT Pro" }));
  await act(async () => sizeRow(rows, "sm").click());
  expect(patches).toEqual([]);
  // A user on a free team who also belongs to a paid team can still switch teams directly.
  const acme = rows.find((row) => row.textContent?.includes("Acme"))!;
  expect(acme.getAttribute("aria-disabled")).not.toBe("true");
  await act(async () => acme.click());
  expect(patches).toEqual([{ team: "acme" }]);
  const subscribe = document.querySelector<HTMLElement>("[data-value='cloudOptions.subscribe']")!;
  expect(subscribe.textContent).toBe(translate("cloudStart.sizeLocked.upgrade", { plan: "cmux NEXT Plus" }));
  await act(async () => subscribe.click());
  expect(calls).toContainEqual({ method: "cloud.plan.subscribe", params: { plan: "next_plus" } });
});

test("an unread plan never locks the chip", async () => {
  const { container, rows } = await openMenu({}, { state: "unknown", id: null, maxSize: null });
  expect(container.querySelector("[data-plan-locked]")).toBeNull();
  expect(sizeRow(rows, "2xl").getAttribute("aria-disabled")).not.toBe("true");
  expect(document.querySelector("[data-value='cloudOptions.subscribe']")).toBeNull();
});
