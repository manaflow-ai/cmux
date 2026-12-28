// l10n-allow-file: test fixture prompts and host words, not shipped UI.
// Cloud plans (cloudPlans.ts, cloudPlanSubscribe.ts) and their cards (CloudStartView): the plan the app's list
// reply names, the pricing dialog for no plan (CloudPricingView), Get <plan>'s host call and its one retry once the
// plan is on, and the folder that needs a larger machine than the plan includes.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import { CloudStartView } from "./CloudStartView";
import {
  currentCloudPlan,
  readCloudPlanFresh,
  refreshCloudMachines,
  resetPlanRereadForTest,
  setCloudPlanForTest,
} from "./cloudMachines";
import {
  CLOUD_PLAN_IDS,
  CLOUD_PLANS,
  CLOUD_RECOMMENDED_PLAN,
  cloudPlanFromReply,
  cloudPlanHoldsSend,
  cloudPlanMachineWords,
  cloudPlansNamed,
  cloudSizeLocked,
  primaryCloudPlan,
  type CloudPlanView,
} from "./cloudPlans";
import { createCloudPlanSubscribe } from "./cloudPlanSubscribe";
import { cloudStartEnded, cloudStartPlanHeld, type CloudStartProgress } from "./cloudStartProgress";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

/// A DOM for the pane: the pricing dialog (Base UI) also needs the pointer, focus and style globals.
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
  setCloudPlanForTest();
});

const begun: CloudStartProgress = { key: "k", task: "fix the build", state: "starting", folder: "paint" };
const NONE: CloudPlanView = { state: "none", id: null, maxSize: null };
const PRO: CloudPlanView = { state: "active", id: "pro", maxSize: "lg" };
const MAX: CloudPlanView = { state: "active", id: "max", maxSize: "2xl" };

/// A host for the store: records each call, and answers or refuses Subscribe.
function fakeHost(refuse?: { message: string }) {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const call = (method: string, params: Record<string, unknown>) => {
    calls.push({ method, params });
    return refuse ? Promise.reject(new Error(refuse.message)) : Promise.resolve({ opened: true });
  };
  return { calls, call };
}

/// The page's key state, driven by the test: `back()` is the page becoming the key one again.
function fakePage() {
  let run: (() => void) | undefined;
  return {
    watchKey: (next: () => void) => {
      run = next;
      return () => {
        run = undefined;
      };
    },
    isKey: () => true,
    back: () => run?.(),
    watching: () => run !== undefined,
  };
}

test("the plan of a list reply: only an explicit none holds a send; unknown, active and an older reply never do", async () => {
  expect(cloudPlanFromReply({ plan: { state: "none", id: null, max_size: null } })).toEqual(NONE);
  expect(cloudPlanFromReply({ plan: { state: "active", id: "pro", max_size: "lg" } })).toEqual(PRO);
  for (const reply of [
    { plan: { state: "unknown", id: null, max_size: null } },
    {},
    { plan: null },
    { plan: "none" },
    { plan: { state: "None" } },
    null,
  ])
    expect(cloudPlanFromReply(reply).state, JSON.stringify(reply)).toBe("unknown");
  expect(cloudPlanFromReply({ plan: { state: "active", id: "pro", max_size: "huge" } }).maxSize).toBeNull();
  expect(cloudPlanHoldsSend(NONE)).toBe(true);
  for (const plan of [PRO, cloudPlanFromReply({}), cloudPlanFromReply({ plan: { state: "unknown" } })])
    expect(cloudPlanHoldsSend(plan)).toBe(false);
  // The page's copy follows the app's reply; a signed-out reply, an older one without `plan`, or a refused read is
  // unknown, never none.
  const read = async (reply: unknown) => {
    await refreshCloudMachines(() => Promise.resolve(reply));
    return currentCloudPlan().state;
  };
  expect(await read({ signedIn: true, loaded: true, machines: [], plan: { state: "none" } })).toBe("none");
  expect(await read({ signedIn: true, loaded: true, machines: [] })).toBe("unknown");
  expect(await read({ signedIn: false, plan: { state: "none" } })).toBe("unknown");
  await read({ signedIn: true, loaded: true, machines: [], plan: { state: "none" } });
  await refreshCloudMachines(() => Promise.reject(new Error("refused")));
  expect(currentCloudPlan().state).toBe("unknown");
});

test("a signed-in reply with an unknown plan is read again until the app names the plan, backing off to one read a minute", async () => {
  setCloudPlanForTest();
  // The test fires each scheduled read itself: `waits` is what the page asked to wait, `fire` runs the pending one.
  const waits: number[] = [];
  let pending: (() => void) | undefined;
  resetPlanRereadForTest((run, ms) => {
    waits.push(ms);
    pending = run;
    return () => (pending = undefined);
  });
  const fire = async () => {
    const run = pending;
    pending = undefined;
    run?.();
    await refreshCloudMachines(() => Promise.reject(new Error("unused: joins the read in flight")));
  };
  // The app is still loading the account (a cold start, a plan read that failed): unknown twice, then Pro.
  const replies: unknown[] = [
    { signedIn: true, loaded: false, machines: [] },
    { signedIn: true, loaded: true, machines: [], plan: { state: "unknown" } },
    { signedIn: true, loaded: true, machines: [], plan: { state: "active", id: "pro", max_size: "lg" } },
  ];
  let asks = 0;
  const call = () => Promise.resolve(replies[Math.min(asks++, replies.length - 1)]);
  await refreshCloudMachines(call);
  expect(currentCloudPlan().state).toBe("unknown");
  await fire();
  await fire();
  expect(currentCloudPlan()).toEqual(PRO);
  expect(asks).toBe(3);
  expect(waits).toEqual([2_000, 4_000]);
  // A known plan stops the reads.
  expect(pending).toBeUndefined();
  // Unknown for a long while: reads wait longer each time, then once a minute, and never stop while signed in.
  waits.length = 0;
  let stuck = 0;
  const unknown = () => (stuck++, Promise.resolve({ signedIn: true, loaded: true, machines: [] }));
  await refreshCloudMachines(unknown);
  for (let i = 0; i < 8 && pending; i += 1) await fire();
  expect(stuck).toBe(9);
  expect(waits).toEqual([2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000, 60_000]);
  expect(pending).toBeDefined();
  // Signed out never reads again.
  setCloudPlanForTest();
  let out = 0;
  await refreshCloudMachines(() => (out++, Promise.resolve({ signedIn: false })));
  expect(pending).toBeUndefined();
  expect(out).toBe(1);
  resetPlanRereadForTest();
});

test("a fresh plan read asks the app past its kept read, and a plain read asked before it never overwrites it", async () => {
  const asked: unknown[] = [];
  const answer = (plan: unknown) => (_method: string, params?: Record<string, unknown>) => {
    asked.push(params);
    return Promise.resolve({ signedIn: true, loaded: true, machines: [], plan });
  };
  expect(await readCloudPlanFresh(answer({ state: "active", id: "pro", max_size: "lg" }))).toEqual(PRO);
  expect(asked).toEqual([{ fresh: true }]);
  expect(currentCloudPlan()).toEqual(PRO);
  // A refused read, or no app to ask, never holds a send.
  expect(await readCloudPlanFresh(() => Promise.reject(new Error("refused")))).toEqual(cloudPlanFromReply({}));
  expect(
    await readCloudPlanFresh(() => Promise.reject(Object.assign(new Error("down"), { code: "native.not_connected" }))),
  ).toEqual(cloudPlanFromReply({}));
  // A plain read (the app's kept, older answer) lands after a fresh one asked later: the fresh answer stays.
  let landOld: (reply: unknown) => void = () => undefined;
  const plain = refreshCloudMachines(() => new Promise((done) => (landOld = done)));
  expect(await readCloudPlanFresh(answer({ state: "active", id: "max", max_size: "2xl" }))).toEqual(MAX);
  landOld({ signedIn: true, loaded: true, machines: [], plan: { state: "none" } });
  await plain;
  expect(currentCloudPlan()).toEqual(MAX);
});

// The pricing dialog (CloudPricingView) is portaled to the document, out of the start's section.
const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]');
const button = (action: string, from: ParentNode = document) =>
  from.querySelector<HTMLButtonElement>(`[data-action="${action}"]`)!;
const planButton = (plan: string) =>
  dialog()!.querySelector<HTMLButtonElement>(`[data-action="subscribe"][data-plan="${plan}"]`)!;
const card = (plan: string) => dialog()!.querySelector<HTMLElement>(`article[data-plan="${plan}"]`)!;
const press = (target: Element, key: string) =>
  act(async () => {
    target.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
  });

test("a send held for want of a plan and the platform's refusal both open the pricing dialog, cmux NEXT Pro featured", async () => {
  const held = cloudStartPlanHeld("plan-held-1", "fix the build", "/Users/me/paint");
  expect(held).toMatchObject({ state: "failed", code: "cloud_plan_required", folder: "paint", refusedHere: true });
  const refused = cloudStartEnded(begun, "k", { ok: false, code: "cloud_plan_required", message: "Needs a plan." });
  const container = installDom();
  root = createRoot(container);
  for (const start of [held, refused!]) {
    await act(async () => root?.render(<CloudStartView start={start} onRunHere={() => undefined} />));
    const modal = dialog()!;
    expect(document.getElementById(modal.getAttribute("aria-labelledby")!)?.textContent).toBe("Cloud needs a plan");
    const group = modal.querySelector('[role="group"]')!;
    expect(group.getAttribute("aria-label")).toBe("Plans");
    const cards = [...group.querySelectorAll<HTMLElement>("article[data-plan]")];
    expect(cards.map((el) => [el.dataset.plan, el.dataset.featured === "true"])).toEqual([
      ["next_plus", false],
      ["next_pro", true],
      ["next_max", false],
    ]);
    expect(cards.map((el) => el.querySelector(".acpmux-pricing-card__name")?.textContent)).toEqual([
      "Plus",
      "Pro",
      "Max",
    ]);
    expect(cards.map((el) => el.querySelector(".acpmux-pricing-card__price strong")?.textContent)).toEqual([
      "$20",
      "$50",
      "$200",
    ]);
    for (const [index, count] of [8, 32, 64].entries()) {
      expect(cards[index].textContent).toContain(`Up to ${count} machines`);
    }
    expect(card("next_max").textContent).toContain("up to 64 machines at once");
    expect(card("next_plus").textContent).toContain("4 vCPU, 16 GB RAM");
    expect(card("next_plus").textContent).toContain("64 GB disk per VM");
    expect(modal.querySelector('article[data-plan="pro"]')).toBeNull();
    expect(planButton("next_pro").textContent).toContain("Get Pro");
    expect(button("run-here", modal)).not.toBeNull();
    expect(container.querySelector(".acpmux-cloud-start__retry")).toBeNull();
    expect(document.activeElement).toBe(planButton("next_pro"));
  }
});

test("the pricing dialog offers the plans a refusal names: cmux NEXT's own by default, the classic ones as before", async () => {
  const classic = cloudStartEnded(begun, "k", {
    ok: false,
    code: "cloud_plan_required",
    details: { plans: ["pro", "max"] },
  });
  expect(classic?.plans).toEqual(["pro", "max"]);
  root = createRoot(installDom());
  await act(async () => root!.render(<CloudStartView start={classic!} />));
  expect([...dialog()!.querySelectorAll<HTMLElement>("article[data-plan]")].map((el) => el.dataset.plan)).toEqual([
    "pro",
    "max",
  ]);
  // cmux NEXT Pro is not offered: the first plan is featured.
  expect(card("pro").dataset.featured).toBe("true");
  expect(planButton("pro").textContent).toContain("Get Pro");
  expect(dialog()!.textContent).toContain("$50");
  expect(card("max").textContent).toContain("up to 5 machines at once");
  expect(card("max").textContent).not.toContain("64 machines");
  expect(dialog()!.textContent).not.toContain("cmux NEXT");
  const next = cloudStartEnded(begun, "k", {
    ok: false,
    code: "cloud_plan_required",
    details: { plans: ["next_pro", "next_max"] },
  });
  expect(next?.plans).toEqual(["next_pro", "next_max"]);
  // A server from before cmux NEXT Plus names two plans: the dialog shows those two, cmux NEXT Pro featured.
  await act(async () => root?.render(<CloudStartView start={next!} />));
  expect([...dialog()!.querySelectorAll<HTMLElement>("article[data-plan]")].map((el) => el.dataset.plan)).toEqual([
    "next_pro",
    "next_max",
  ]);
  expect(card("next_pro").dataset.featured).toBe("true");
  // The platform's offer with cmux NEXT Plus, in its order.
  expect(cloudPlansNamed({ plans: ["next_plus", "next_pro", "next_max"] })).toEqual([
    "next_plus",
    "next_pro",
    "next_max",
  ]);
  expect(CLOUD_PLAN_IDS).toEqual(["next_plus", "next_pro", "next_max"]);
  expect(CLOUD_PLANS.next_plus).toEqual({
    name: "cmux NEXT Plus",
    shortName: "Plus",
    price: "$20",
    cpu: 4,
    memory: 16,
    disk: 64,
    maxActive: 8,
  });
  expect(CLOUD_RECOMMENDED_PLAN).toBe("next_pro");
  expect(primaryCloudPlan(CLOUD_PLAN_IDS)).toBe("next_pro");
  expect(primaryCloudPlan(["pro", "max"])).toBe("pro");
  expect(primaryCloudPlan([])).toBeUndefined();
  expect(cloudPlanMachineWords("next_plus")).toBe("4 vCPU and 16 GB memory");
  expect(cloudPlanMachineWords("next_pro")).toBe("8 vCPU and 32 GB memory");
  expect(cloudPlanMachineWords("pro")).toBe("8 vCPU and 16 GB memory");
  // A size refusal on cmux NEXT Plus names cmux NEXT Pro.
  expect(cloudSizeLocked({ needed: "lg", allowed: "md", upgrade_plan: "next_pro" })).toEqual({
    needed: "lg",
    allowed: "md",
    upgradePlan: "next_pro",
  });
  // Unknown or no plans: the dialog's own offer.
  expect(cloudPlansNamed({ plans: ["ultra", 1] })).toBeUndefined();
  expect(cloudPlansNamed({ plans: ["next_max", "next_max", "ultra"] })).toEqual(["next_max"]);
  expect(cloudPlansNamed(null)).toBeUndefined();
  // A later refusal that names none drops what an earlier one named.
  const again = cloudStartEnded({ ...classic!, state: "starting" }, "k", { ok: false, code: "cloud_plan_required" });
  expect(again?.plans).toBeUndefined();
});

test("arrow keys move and wrap focus across plan cards", async () => {
  const host = fakeHost();
  const store = createCloudPlanSubscribe({ ...host, ...fakePage(), readPlan: async () => NONE });
  root = createRoot(installDom());
  const held = cloudStartPlanHeld("plan-held-1", "fix the build", undefined);
  await act(async () => root?.render(<CloudStartView start={held} planStore={store} />));
  await press(planButton("next_pro"), "ArrowRight");
  expect(card("next_max").dataset.featured).toBe("true");
  expect(document.activeElement).toBe(planButton("next_max"));
  await press(planButton("next_max"), "ArrowRight");
  expect(card("next_plus").dataset.featured).toBe("true");
  expect(document.activeElement).toBe(planButton("next_plus"));
  await press(planButton("next_plus"), "ArrowLeft");
  expect(card("next_max").dataset.featured).toBe("true");
  await act(async () => planButton("next_max").click());
  expect(host.calls).toEqual([{ method: "cloud.plan.subscribe", params: { plan: "next_max" } }]);
  expect(store.snapshot().waiting).toBe(true);
});

test("Get <plan> asks the host for its plan; a refusal says why under the cards", async () => {
  const host = fakeHost();
  const page = fakePage();
  const store = createCloudPlanSubscribe({ ...host, ...page, readPlan: async () => NONE });
  root = createRoot(installDom());
  const held = cloudStartPlanHeld("plan-held-1", "fix the build", undefined);
  await act(async () => root?.render(<CloudStartView start={held} planStore={store} />));
  await act(async () => planButton("next_max").click());
  expect(host.calls).toEqual([{ method: "cloud.plan.subscribe", params: { plan: "next_max" } }]);
  expect(store.snapshot().waiting).toBe(true);
  const refusing = fakeHost({ message: "Checkout isn't available for this team." });
  const refusedStore = createCloudPlanSubscribe({ ...refusing, ...fakePage() });
  await act(async () =>
    root?.render(<CloudStartView start={{ ...held, key: "plan-held-2" }} planStore={refusedStore} />),
  );
  await act(async () => planButton("next_pro").click());
  expect(refusing.calls).toEqual([{ method: "cloud.plan.subscribe", params: { plan: "next_pro" } }]);
  const error = dialog()?.querySelector('output[role="alert"][data-subscribe-error]');
  expect(error?.textContent).toBe("Checkout isn't available for this team.");
  expect(planButton("next_pro").disabled).toBe(false);
  expect(refusedStore.snapshot().waiting).toBe(false);
});

test("Escape and the close button each end the hold; the message stays in the chat", async () => {
  const container = installDom();
  root = createRoot(container);
  let dismissals = 0;
  const dismiss = [
    () => press(planButton("next_pro"), "Escape"),
    () => act(async () => button("close-pricing", dialog()!).click()),
  ];
  for (const [index, close] of dismiss.entries()) {
    await act(async () =>
      root?.render(
        <CloudStartView
          start={cloudStartPlanHeld(`plan-held-${index}`, "fix the build", undefined)}
          onDismiss={() => void dismissals++}
        />,
      ),
    );
    expect(dialog()).not.toBeNull();
    expect(container.textContent).toBe("fix the build");
    await close();
    expect(dismissals).toBe(index + 1);
    expect(dialog()).toBeNull();
    expect(container.textContent).toBe("fix the build");
  }
});

test("back from the browser, the plan is read again and the held start goes once it is on, only once", async () => {
  const host = fakeHost();
  const page = fakePage();
  const plans: CloudPlanView[] = [NONE, PRO, PRO];
  let reads = 0;
  let retried = 0;
  const store = createCloudPlanSubscribe({
    ...host,
    ...page,
    readPlan: async () => plans[reads++] ?? PRO,
    onReady: () => void retried++,
  });
  // Before Subscribe, the page becoming the key one reads nothing.
  page.back();
  expect(reads).toBe(0);
  store.start("pro", (plan) => plan.state === "active");
  await Promise.resolve();
  expect(page.watching()).toBe(true);
  // Still no plan: the card stays, and the next return reads again.
  page.back();
  await Promise.resolve();
  await Promise.resolve();
  expect(retried).toBe(0);
  page.back();
  await Promise.resolve();
  await Promise.resolve();
  expect(retried).toBe(1);
  expect(store.snapshot().waiting).toBe(false);
  expect(page.watching()).toBe(false);
  page.back();
  await Promise.resolve();
  expect(retried).toBe(1);
  expect(reads).toBe(2);
  // A reset (the card went) drops a wait: a plan read after it starts nothing.
  let droppedRetries = 0;
  const droppedPage = fakePage();
  const second = createCloudPlanSubscribe({
    ...fakeHost(),
    ...droppedPage,
    readPlan: async () => PRO,
    onReady: () => void droppedRetries++,
  });
  second.start("max", (plan) => plan.state === "active");
  await Promise.resolve();
  second.reset();
  droppedPage.back();
  await Promise.resolve();
  expect(droppedRetries).toBe(0);
  expect(second.snapshot().waiting).toBe(false);
});

test("a folder that needs a larger machine names its size, offers the plan that includes it, This Mac and Retry", async () => {
  const locked = cloudStartEnded(begun, "k", {
    ok: false,
    code: "cloud_size_locked",
    details: { needed: "xl", allowed: "lg", upgrade_plan: "max", folder_bytes: 60_000_000_000 },
  });
  expect(locked).toMatchObject({
    state: "failed",
    code: "cloud_size_locked",
    retryable: true,
    sizeLocked: { needed: "xl", allowed: "lg", upgradePlan: "max" },
    message: "This folder needs a machine with 16 vCPU and 32 GB memory, more than your plan includes.",
  });
  const host = fakeHost();
  const page = fakePage();
  const plans: CloudPlanView[] = [PRO, MAX];
  let retried = 0;
  const store = createCloudPlanSubscribe({
    ...host,
    ...page,
    readPlan: async () => plans.shift() ?? MAX,
    onReady: () => void retried++,
  });
  const container = installDom();
  root = createRoot(container);
  await act(async () =>
    root?.render(
      <CloudStartView start={locked!} planStore={store} onRunHere={() => undefined} onRetry={() => undefined} />,
    ),
  );
  expect(container.textContent).toContain("16 vCPU and 32 GB memory");
  expect(container.textContent).not.toContain("xl");
  const buttons = [...container.querySelectorAll<HTMLButtonElement>("[data-size-locked] button")];
  expect(buttons.map((button) => [button.textContent, button.getAttribute("data-role")])).toEqual([
    ["Upgrade to Max", "default"],
    ["Run on This Mac", null],
    ["Retry", null],
  ]);
  // One Retry only: the generic retry row stays out.
  expect(container.querySelectorAll(".acpmux-cloud-start__retry")).toHaveLength(1);
  await act(async () => buttons[0]?.click());
  expect(host.calls).toEqual([{ method: "cloud.plan.subscribe", params: { plan: "max" } }]);
  // Still on Pro (largest lg): the start waits; on Max it goes, once.
  await act(async () => page.back());
  expect(retried).toBe(0);
  await act(async () => page.back());
  expect(retried).toBe(1);
  // On the largest plan already: too large for Cloud, no upgrade, This Mac leads.
  const largest = cloudStartEnded(begun, "k", {
    ok: false,
    code: "cloud_size_locked",
    details: { needed: "xl", allowed: "lg", upgrade_plan: null },
  });
  expect(largest?.message).toBe("This folder is too large for Cloud. It needs 16 vCPU and 32 GB memory.");
  const html = renderToStaticMarkup(
    <CloudStartView start={largest!} onRunHere={() => undefined} onRetry={() => undefined} />,
  );
  expect(html).not.toContain('data-action="upgrade"');
  expect(html).toContain('data-action="run-here" data-role="default">Run on This Mac</button>');
  // cmux NEXT Pro past its largest: Upgrade to cmux NEXT Max, by its product name.
  const next = cloudStartEnded(begun, "k", {
    ok: false,
    code: "cloud_size_locked",
    details: { needed: "xl", allowed: "lg", upgrade_plan: "next_max" },
  });
  expect(next?.sizeLocked?.upgradePlan).toBe("next_max");
  expect(renderToStaticMarkup(<CloudStartView start={next!} onRunHere={() => undefined} />)).toContain(
    'data-plan="next_max"',
  );
  expect(renderToStaticMarkup(<CloudStartView start={next!} onRunHere={() => undefined} />)).toContain(
    "Upgrade to cmux NEXT Max",
  );
  // Malformed details: no size card, the host's words and its own Retry.
  expect(cloudSizeLocked({ needed: "huge" })).toBeUndefined();
  expect(cloudSizeLocked({ needed: "md", upgrade_plan: "ultra" })).toEqual({
    needed: "md",
    allowed: null,
    upgradePlan: null,
  });
});
