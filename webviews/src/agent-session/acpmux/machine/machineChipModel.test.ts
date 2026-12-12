// The machine chip's words (machineChipModel.ts): what the app's `place` says becomes the chip's
// state and dot; nothing here decides a move.
import { expect, test } from "bun:test";
import { placeOf, type MoveView, type PlaceState } from "../place/placeModel";
import { machineChipDot, machineChipState, machineWhere } from "./machineChipModel";

const MOVE: MoveView = {
  session: "s",
  direction: "toCloud",
  trigger: "person",
  from: "Studio",
  to: "Cloud",
  state: "moving",
  step: "preflight",
  stepIndex: 0,
  stepCount: 8,
  startedMs: 0,
  elapsedMs: 0,
  budgetMs: 10_000,
  overBudget: false,
  canCancel: true,
  finishing: false,
  runsAt: "local",
  carries: [],
  interruptsTurn: false,
  canRetry: false,
};

const local = (move?: Partial<MoveView>): PlaceState => ({
  mode: "local",
  at: "local",
  ...(move ? { move: { ...MOVE, ...move } } : {}),
});

test("a move to Cloud reads Setting up, then Copying files, then Moving", () => {
  expect(machineChipState(local({ step: "machine", stepIndex: 1 }))).toBe("settingUp");
  expect(machineChipState(local({ step: "sync", stepIndex: 2 }))).toBe("copying");
  expect(machineChipState(local({ step: "attach", stepIndex: 6 }))).toBe("switching");
});

test("a move back reads Capturing until it commits, then Restoring", () => {
  expect(machineChipState(local({ direction: "toLocal", step: "carry", stepIndex: 4 }))).toBe("capturing");
  expect(machineChipState(local({ direction: "toLocal", step: "commit", stepIndex: 5 }))).toBe("restoring");
});

test("a stopped move is failed before its files copied and partly copied after", () => {
  expect(machineChipState(local({ state: "failed", step: "machine", stepIndex: 1 }))).toBe("failed");
  expect(machineChipState(local({ state: "failed", step: "sync", stepIndex: 2 }))).toBe("partial");
  expect(machineChipDot("partial")).toBe("error");
});

test("a finished or cancelled move says nothing; a sleeping machine is paused and grey", () => {
  expect(machineChipState(local({ state: "live" }))).toBe("ready");
  expect(machineChipState(local({ state: "cancelled" }))).toBe("ready");
  const sleeping = placeOf({
    mode: "cloud",
    at: "cloud",
    status: { session_id: "s", home: "cloud", phase: "sleeping", size: { mode: "auto" }, sleep: { mode: "auto" } },
  });
  expect(machineChipState(sleeping)).toBe("paused");
  expect(machineChipDot("paused")).toBe("idle");
  expect(machineChipDot("ready")).toBe("live");
});

test("the app's place names where the chat runs over the page's guess", () => {
  expect(
    machineWhere(placeOf({ mode: "cloud", at: "cloud", cloudName: "atlas" }), { kind: "local", name: "Studio" }),
  ).toEqual({
    kind: "cloud",
    name: "atlas",
  });
  expect(machineWhere(local(), { kind: "cloud", name: "atlas" })).toEqual({ kind: "local" });
  expect(machineWhere(undefined, { kind: "ssh", name: "box" })).toEqual({ kind: "ssh", name: "box" });
});
