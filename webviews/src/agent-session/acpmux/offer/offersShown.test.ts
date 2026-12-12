import { afterEach, beforeEach, expect, test } from "bun:test";
import { applyHostEvent } from "../pageHost";
import { offersShown, setSuggestedTasks, subscribeSuggestedTasks } from "./offersShown";

const scope = globalThis as Record<string, unknown>;
let savedWindow: unknown;

beforeEach(() => {
  savedWindow = scope.window;
  scope.window = {};
});

afterEach(() => {
  setSuggestedTasks(false);
  if (savedWindow === undefined) delete scope.window;
  else scope.window = savedWindow;
});

test("pageHost suggestedTasks event turns offersShown on before any bridge mounts", () => {
  expect(offersShown()).toBe(false);
  applyHostEvent({ kind: "suggestedTasks", value: true });
  expect(offersShown()).toBe(true);
  applyHostEvent({ kind: "suggestedTasks", value: false });
  expect(offersShown()).toBe(false);
});

test("suggestedTasks notifies every mounted view listener once per state change", () => {
  const hits: string[] = [];
  const offA = subscribeSuggestedTasks(() => hits.push("a"));
  const offB = subscribeSuggestedTasks(() => hits.push("b"));

  applyHostEvent({ kind: "suggestedTasks", value: true });
  expect(hits).toEqual(["a", "b"]);

  // Repeating the same state notifies nobody.
  applyHostEvent({ kind: "suggestedTasks", value: true });
  expect(hits).toEqual(["a", "b"]);

  offA();
  applyHostEvent({ kind: "suggestedTasks", value: false });
  expect(hits).toEqual(["a", "b", "b"]);
  offB();
});
