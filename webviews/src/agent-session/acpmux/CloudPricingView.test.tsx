// The Studio Cards pricing dialog over a Cloud send with no plan (CloudPricingView.tsx):
// three monochrome plan cards with Pro featured and focused first, arrow keys move across cards,
// Get <plan> asks the host for that plan's checkout, Run on This Mac runs locally, See all plans
// opens the public plans page, and the close button ends the hold.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { CloudPricingView } from "./CloudPricingView";
import { createCloudPlanSubscribe } from "./cloudPlanSubscribe";
import type { CloudPlanId, CloudPlanView } from "./cloudPlans";
import { settleReact } from "../../../test/support/domTeardown";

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
    Element: win.Element,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.PointerEvent,
    FocusEvent: win.FocusEvent,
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

const NONE: CloudPlanView = { state: "none", id: null, maxSize: null };
const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]')!;
const button = (action: string) => dialog().querySelector<HTMLButtonElement>(`[data-action="${action}"]`)!;
const planButton = (plan: string) =>
  dialog().querySelector<HTMLButtonElement>(`[data-action="subscribe"][data-plan="${plan}"]`)!;
const card = (plan: string) => dialog().querySelector<HTMLElement>(`article[data-plan="${plan}"]`)!;
const press = (target: Element, key: string) =>
  act(async () => {
    target.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
  });

async function mount(plans?: readonly CloudPlanId[]) {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const opened: string[] = [];
  let dismissals = 0;
  let localRuns = 0;
  const store = createCloudPlanSubscribe({
    call: async (method, params) => {
      calls.push({ method, params });
      return { opened: true };
    },
    watchKey: () => () => undefined,
    isKey: () => false,
    readPlan: async () => NONE,
  });
  root = createRoot(installDom());
  await act(async () =>
    root?.render(
      <CloudPricingView
        plans={plans}
        planStore={store}
        runHereLabel="Run on This Mac"
        onRunHere={() => void localRuns++}
        openURL={(url) => opened.push(url)}
        onDismiss={() => void dismissals++}
      />,
    ),
  );
  return { calls, opened, store, dismissals: () => dismissals, localRuns: () => localRuns };
}

test("Pro is featured and focused first with three direct plan cards", async () => {
  await mount();
  expect(card("next_pro").dataset.featured).toBe("true");
  expect(card("next_plus").dataset.featured).toBeUndefined();
  expect(card("next_max").dataset.featured).toBeUndefined();
  expect(card("next_max").querySelector(".acpmux-pricing-card__tagline")?.textContent).toContain("up to 64 machines");
  expect(document.activeElement).toBe(planButton("next_pro"));
  expect(planButton("next_plus").textContent).toContain("Get Plus");
  expect(planButton("next_pro").textContent).toContain("Get Pro");
  expect(planButton("next_max").textContent).toContain("Get Max");
  expect(
    [...dialog().querySelectorAll<HTMLElement>(".acpmux-pricing-card")].map(
      (el) => el.querySelector(".acpmux-pricing-card__price")?.textContent,
    ),
  ).toEqual(["$20/mo", "$50/mo", "$200/mo"]);
  expect(
    [...dialog().querySelectorAll<HTMLElement>(".acpmux-pricing-card")].map((el) =>
      Array.from(el.querySelectorAll(".acpmux-pricing-card__specs li"), (li) => li.textContent),
    ),
  ).toEqual([
    ["4 vCPU, 16 GB RAM", "64 GB disk per VM", "Up to 8 machines", "30,000 machine minutes"],
    ["8 vCPU, 32 GB RAM", "128 GB disk per VM", "Up to 32 machines", "75,000 machine minutes"],
    ["32 vCPU, 64 GB RAM", "256 GB disk per VM", "Up to 64 machines", "300,000 machine minutes"],
  ]);
});

test("a Classic Max offer shows its own concurrency limit and no NEXT minutes", async () => {
  await mount(["pro", "max"]);
  expect(card("max").querySelector(".acpmux-pricing-card__tagline")?.textContent).toContain("up to 5 machines");
  expect(card("max").textContent).toContain("Up to 5 machines");
  expect(card("max").textContent).not.toContain("machine minutes");
});

test("arrow keys move focus and featured state across cards", async () => {
  await mount();
  await press(planButton("next_pro"), "ArrowRight");
  expect(card("next_max").dataset.featured).toBe("true");
  expect(document.activeElement).toBe(planButton("next_max"));
  await press(planButton("next_max"), "ArrowRight");
  expect(card("next_plus").dataset.featured).toBe("true");
  expect(document.activeElement).toBe(planButton("next_plus"));
  await press(planButton("next_plus"), "ArrowLeft");
  expect(card("next_max").dataset.featured).toBe("true");
});

test("clicking Get <plan> asks the host for that plan's checkout", async () => {
  const { calls, store } = await mount();
  await act(async () => planButton("next_plus").click());
  expect(calls).toEqual([{ method: "cloud.plan.subscribe", params: { plan: "next_plus" } }]);
  expect(store.snapshot().waiting).toBe(true);
});

test("Run on This Mac and See all plans trigger their handlers without subscribing", async () => {
  const { calls, opened, localRuns, dismissals } = await mount();
  await act(async () => button("run-here").click());
  expect(localRuns()).toBe(1);
  await act(async () => button("see-all-plans").click());
  expect(opened).toEqual(["https://cmux.com/next/pricing"]);
  expect(calls).toEqual([]);
  expect(dismissals()).toBe(0);
});

test("the close button ends the hold and closes the dialog", async () => {
  const { calls, dismissals } = await mount();
  await act(async () => button("close-pricing").click());
  expect(dismissals()).toBe(1);
  expect(document.querySelector('[role="dialog"]')).toBeNull();
  expect(calls).toEqual([]);
});
