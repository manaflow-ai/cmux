// The composer has no Local/Cloud place picker, even when Cloud feature flags are enabled.
// Leo: "austin's dev build also had a thing in the composer: local/cloud. but that picker i thought we removed it.
// we should remove it. even if cloud is feature flagged we decieded against that design"
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import type { Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../../test/support/importWithDom";
import { settleReact } from "../../../test/support/domTeardown";

const { createRoot } = await importWithDom(() => import("react-dom/client"));
const { Composer } = await importWithDom(() => import("./Composer"));
const { assistant, chat, user } = await importWithDom(() => import("../../gallery/fixtures/acpmux"));
const { resetHeaderStateForTests, setHeaderState } = await importWithDom(() => import("./header/headerState"));
const { setExperimentSwitches } = await importWithDom(() => import("../../experiments/switches"));

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "IS_REACT_ACT_ENVIRONMENT",
  "ResizeObserver",
] as const;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  resetHeaderStateForTests();
  setExperimentSwitches({});
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const Chips = () => <span data-test-chips="" />;

async function draw(snapshot: ReturnType<typeof chat>): Promise<HTMLElement> {
  dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window as unknown as Record<string, unknown>;
  for (const key of KEYS) {
    saved.set(key, scope[key]);
    scope[key] = key === "window" ? dom.window : key === "IS_REACT_ACT_ENVIRONMENT" ? true : win[key];
  }
  for (const key of ["requestAnimationFrame", "cancelAnimationFrame", "getComputedStyle"] as const)
    scope[key] = (win[key] as (...args: unknown[]) => unknown).bind(dom.window);
  scope.ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  const container = dom.window.document.getElementById("root") as unknown as HTMLElement;
  root = createRoot(container);
  await act(async () => {
    root!.render(<Composer snapshot={snapshot} chips={Chips} onSend={() => true} onStop={() => undefined} />);
  });
  return container;
}

test("a started chat composer draws no Local/Cloud place picker even with Cloud flags on", async () => {
  setExperimentSwitches({ cloudRelease: true, cloudToggle: true });
  setHeaderState({ place: { mode: "local", at: "local", modes: ["local", "cloud", "auto"] } });
  const page = await draw(chat([user("Add retries", 2), assistant("Done.", 1)]));
  expect(page.querySelector("[data-test-chips]")).not.toBeNull();
  expect(page.querySelector('button[data-menu="Place"]')).toBeNull();
  expect(page.querySelector(".acpmux-place-chip")).toBeNull();
  expect(page.querySelector(".acpmux-hybrid-tri")).toBeNull();
});
