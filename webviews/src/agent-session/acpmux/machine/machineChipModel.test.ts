// The machine chip's words and rows (machineChipModel.ts, machineOffer.ts): what the app's `place`
// says becomes the chip's state, dot and toggles; nothing here decides a move or a size.
import { expect, test } from "bun:test";
import { placeOf, type MoveView, type PlaceState } from "../place/placeModel";
import { machineChipDot, machineChipState, machineToggleOn, machineWhere } from "./machineChipModel";
import { machineOfferOf } from "./machineOffer";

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

test("place.machine parses the sizes and toggles the app offers and drops what it does not know", () => {
  const offer = machineOfferOf({
    sizes: [
      { id: "medium", vcpu: 4, memoryGib: 8, current: true },
      { id: "huge", vcpu: 64, memoryGib: 256 },
      { id: "xlarge", vcpu: 16, memoryGib: 24, why: "plan", plan: "Max" },
      { id: "large", vcpu: "8" },
    ],
    resizeLive: true,
    toggles: ["autoPause", "teleport"],
  });
  expect(offer).toEqual({
    sizes: [
      { id: "medium", vcpu: 4, memoryGib: 8, current: true },
      { id: "xlarge", vcpu: 16, memoryGib: 24, why: "plan", plan: "Max" },
    ],
    resizeLive: true,
    toggles: ["autoPause"],
  });
  expect(placeOf({ mode: "cloud", at: "cloud", machine: { toggles: ["resident"], resident: true } })?.machine).toEqual({
    toggles: ["resident"],
    resident: true,
  });
  expect(machineOfferOf("nope")).toBeUndefined();
});

test("the toggles read the chat's computer status: Auto is on, a pinned size or kept-awake machine is off", () => {
  const status = (size: object, sleep: object) =>
    placeOf({
      mode: "cloud",
      at: "cloud",
      status: { session_id: "s", home: "cloud", phase: "running", size, sleep },
    });
  expect(machineToggleOn(status({ mode: "auto" }, { mode: "auto" }), "autoSize")).toBe(true);
  expect(machineToggleOn(status({ mode: "pinned", vcpu: 8, memory_gib: 16 }, { mode: "auto" }), "autoSize")).toBe(
    false,
  );
  expect(machineToggleOn(status({ mode: "auto" }, { mode: "keep_awake" }), "autoPause")).toBe(false);
  expect(machineToggleOn(undefined, "resident")).toBe(false);
});
