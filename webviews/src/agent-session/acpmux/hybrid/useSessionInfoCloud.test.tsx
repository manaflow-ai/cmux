import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { setExperimentSwitches } from "../../../experiments/switches";
import { resetHeaderStateForTests, setHeaderState } from "../header/headerState";
import { CLOUD_TOGGLE_SWITCH } from "./hybridModel";
import type { SessionInfoCloudControl } from "./SessionInfoCloud";
import { useCloudGate, useSessionInfoCloud } from "./useSessionInfoCloud";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const KEYS = ["window", "document", "navigator", "HTMLElement", "Node", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = new Map<string, { value: unknown } | undefined>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
  for (const key of KEYS) saved.set(key, key in scope ? { value: scope[key] } : undefined);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  resetHeaderStateForTests();
  await act(async () => setExperimentSwitches({}));
  await settleReact();
  dom.window.close();
  for (const key of KEYS) {
    const before = saved.get(key);
    if (before) scope[key] = before.value;
    else delete scope[key];
  }
});

let seen: { control: SessionInfoCloudControl | undefined; gate: ReturnType<typeof useCloudGate> } | undefined;
function Probe() {
  seen = { control: useSessionInfoCloud("s"), gate: useCloudGate() };
  return null;
}
const render = (place: unknown) => {
  setHeaderState({ place });
  root ??= createRoot(dom.window.document.getElementById("root")!);
  act(() => root!.render(<Probe />));
  return seen!;
};

const KEEP = { lit: false, used: 0, total: 1 };

test("Rust's subscription gate closes Cloud and AutoCloud for a chat already in Cloud, and drops Keep Running", async () => {
  await act(async () => setExperimentSwitches({ [CLOUD_TOGGLE_SWITCH]: true }));
  const gated = render({
    mode: "cloud",
    at: "cloud",
    modes: ["local", "auto", "cloud"],
    keep: KEEP,
    gate: { why: "no-plan" },
  });
  expect(gated.gate).toEqual({ why: "no-plan" });
  expect(gated.control?.blocked).toEqual({ why: "no-plan" });
  expect(gated.control?.setLit).toBeUndefined();
});

test("without the gate, blocked and Keep Running are Rust's own", async () => {
  await act(async () => setExperimentSwitches({ [CLOUD_TOGGLE_SWITCH]: true }));
  const open = render({ mode: "auto", at: "local", modes: ["local", "auto", "cloud"], keep: KEEP });
  expect(open.gate).toBeUndefined();
  expect(open.control?.blocked).toBeUndefined();
  expect(open.control?.setLit).toBeDefined();
  const blocked = render({
    mode: "local",
    at: "local",
    modes: ["local", "auto", "cloud"],
    blocked: { why: "signed-out" },
  });
  expect(blocked.control?.blocked).toEqual({ why: "signed-out" });
});
