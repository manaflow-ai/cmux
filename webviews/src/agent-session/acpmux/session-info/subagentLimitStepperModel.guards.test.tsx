import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { SubsessionLimits } from "../model";
import { MAX_RUNNING } from "../subsessionLimits";
import { useSubagentLimitController, type SubagentLimitController } from "./subagentLimitStepperModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

test("useSubagentLimitController resets across chat switches, ignores stale rejections, and skips no-op steps", async () => {
  const calls: Array<{ value: number | null; from?: number; resolve: () => void; reject: (e: Error) => void }> = [];
  const onSet = (value: number | null, from?: number) =>
    new Promise<void>((resolve, reject) => {
      calls.push({ value, from, resolve, reject });
    });

  let latest!: SubagentLimitController;
  function Probe({ chatId, limits }: { chatId: string; limits: SubsessionLimits }) {
    latest = useSubagentLimitController({ chatId, limits, onSet });
    return <span data-state={latest.state ?? "idle"}>{latest.max}</span>;
  }

  const limitsA: SubsessionLimits = { maxRunning: 4, maxRunningSource: "session", running: 1, queued: 0 };
  const limitsB: SubsessionLimits = { maxRunning: MAX_RUNNING.min, maxRunningSource: "default", running: 0, queued: 0 };

  act(() => root!.render(<Probe chatId="chat-a" limits={limitsA} />));
  // Click + (#1, slow, will reject) then + (#2, fast, succeeds).
  await act(async () => {
    latest.step(1);
    latest.step(1);
  });
  expect(calls.map((c) => c.value)).toEqual([5, 6]);
  expect(latest.state).toBe("pending");

  await act(async () => {
    calls[1]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  // Stale rejection from #1 must not surface Refused after newer #2 succeeded.
  await act(async () => {
    calls[0]!.reject(new Error("stale"));
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(latest.state).toBeUndefined();

  // Start #3 on chat-a, then switch to chat-b and back to chat-a: pending must reset and #3 must be dropped.
  await act(async () => {
    latest.step(1);
  });
  expect(latest.state).toBe("pending");

  act(() => root!.render(<Probe chatId="chat-b" limits={limitsB} />));
  expect(latest.state).toBeUndefined();
  expect(latest.max).toBe(MAX_RUNNING.min);

  // Stepping below min is a no-op and does not fire onSet.
  await act(async () => {
    latest.step(-1);
  });
  expect(calls.length).toBe(3);

  act(() => root!.render(<Probe chatId="chat-a" limits={limitsA} />));
  await act(async () => {
    calls[2]!.reject(new Error("old chat"));
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(latest.state).toBeUndefined();
});
