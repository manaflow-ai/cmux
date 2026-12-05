import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { NEW_TAB_RETRY_MS, resetNewTabForTests, useNewTabModules, type NewTabModules } from "./newTabLoader";
import { settleReact } from "../../../../test/support/domTeardown";

// Leo, of NIGHTLY's New Tab pages: "anyways it mostly just doesnt load". A New Tab page holds its
// paint report until its lazy chunk draws; one failed chunk load used to leave the screen empty
// for good (the effect never ran again), so the pane stalled at `connected` past 10 s.

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "IS_REACT_ACT_ENVIRONMENT"]) saved.set(key, scope[key]);
  Object.assign(scope, { window: dom.window, document: dom.window.document, IS_REACT_ACT_ENVIRONMENT: true });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  jest.useRealTimers();
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  resetNewTabForTests();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

const fakeModules = {} as NewTabModules;

function Probe() {
  const modules = useNewTabModules();
  return <span id="probe">{modules ? "drawn" : "empty"}</span>;
}

const probe = () => dom!.window.document.getElementById("probe")?.textContent;

test("a mounted New Tab screen draws after its chunk's first load fails", async () => {
  jest.useFakeTimers();
  let calls = 0;
  resetNewTabForTests(() => {
    calls += 1;
    return calls === 1 ? Promise.reject(new Error("chunk load failed")) : Promise.resolve(fakeModules);
  });
  await act(async () => root!.render(<Probe />));
  expect(probe()).toBe("empty");
  expect(calls).toBe(1);
  await act(async () => void jest.advanceTimersByTime(NEW_TAB_RETRY_MS[0]));
  expect(calls).toBe(2);
  expect(probe()).toBe("drawn");
});

test("an unmounted screen stops retrying", async () => {
  jest.useFakeTimers();
  let calls = 0;
  resetNewTabForTests(() => {
    calls += 1;
    return Promise.reject(new Error("chunk load failed"));
  });
  await act(async () => root!.render(<Probe />));
  expect(calls).toBe(1);
  act(() => root!.unmount());
  root = undefined;
  jest.advanceTimersByTime(NEW_TAB_RETRY_MS[0] * 100);
  expect(calls).toBe(1);
});
