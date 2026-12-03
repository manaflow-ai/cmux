// The machine chip's words (machineChipModel.ts): what the app's `place` says becomes the chip's
// state and dot; nothing here decides a move.
import { expect, test } from "bun:test";
import { placeOf, type MoveView, type PlaceState } from "../place/placeModel";
import {
  anyMachineMenuRow,
  machineChipDot,
  machineChipState,
  machineChipStateWith,
  machineMenuRows,
  machineWhere,
  moveDestinationName,
  otherMoveTargets,
  shownMachineName,
  machineChipStatus,
  failedLines,
  failedText,
} from "./machineChipModel";
import { isRawMachineId } from "../machineCardText";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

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

test("Rust's move.chipState wins over step-index inference when provided", () => {
  const fromRust = placeOf({
    mode: "local",
    at: "local",
    move: {
      session: "s",
      direction: "toCloud",
      state: "moving",
      chipState: "switching",
      step: "preflight",
      stepIndex: 0,
      stepCount: 8,
    },
  });
  expect(fromRust?.move?.chipState).toBe("switching");
  expect(machineChipState(fromRust)).toBe("switching");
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
  expect(machineChipState(sleeping)).toBe("asleep");
  expect(machineChipDot("asleep")).toBe("idle");
  expect(machineChipDot("ready")).toBe("none");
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

test("an id is never shown as a machine's name; a name that only looks technical is", () => {
  for (const id of [
    "chat-9e1847ba4db343bc",
    "9e1847ba4db343bc",
    "vm_0f3a9c1d77e24b6a",
    "01a18a35-b1e8-7951-ba2f-3c5d9e7f1a2b",
    "lease-lease_1jj_fd49a593",
    "lease_z0_5c66c087",
  ])
    expect(isRawMachineId(id)).toBe(true);
  for (const name of ["atlas-box", "build-20261201", "Studio", "gpu-box-2", "cmux-dev-a1b2c3", "lease-box", "lease-2"])
    expect(isRawMachineId(name)).toBe(false);
  expect(shownMachineName("chat-9e1847ba4db343bc")).toBeUndefined();
  expect(shownMachineName("  ")).toBeUndefined();
  expect(shownMachineName(undefined)).toBeUndefined();
  expect(shownMachineName(" atlas-box ")).toBe("atlas-box");
});

test("with no move and no app status, the account's record of the machine sets the chip's state", () => {
  expect(machineChipStateWith("ready", "paused")).toBe("asleep");
  expect(machineChipStateWith("ready", "pausing")).toBe("asleep");
  for (const stage of ["requesting", "creating", "booting", "connecting", "resuming"])
    expect(machineChipStateWith("ready", stage)).toBe("waking");
  expect(machineChipStateWith("ready", "failed")).toBe("machineFailed");
  expect(machineChipStateWith("ready", "deleting")).toBe("leaving");
  expect(machineChipStateWith("ready", "ready")).toBe("ready");
  expect(machineChipStateWith("ready", undefined)).toBe("ready");
  // A move or the app's own status wins over the record.
  expect(machineChipStateWith("capturing", "paused")).toBe("capturing");
  expect(machineChipStateWith("failed", "ready")).toBe("failed");
  expect(machineChipDot("waking")).toBe("busy");
  expect(machineChipDot("machineFailed")).toBe("error");
  // Being deleted: grey, never the green of a machine that is up.
  expect(machineChipDot("leaving")).toBe("idle");
});

test("the menu's rows: one way to start each move, and never an empty menu", () => {
  const on = { cancel: false, toCloud: false, devices: false, nowhere: false, failed: false, retry: false };
  const base = { onCloud: false, move: undefined, canMoveToCloud: true, canBringBack: false, devices: 0 };
  expect(machineMenuRows(base)).toEqual({ ...on, toCloud: true });
  // A move in flight offers Cancel alone: no second move can start under it.
  expect(machineMenuRows({ ...base, move: { state: "moving", canCancel: true, canRetry: false } })).toEqual({
    ...on,
    cancel: true,
  });
  // Past the point of no return there is nothing to pick, and no separator over nothing.
  const finishing = machineMenuRows({ ...base, move: { state: "moving", canCancel: false, canRetry: false } });
  expect(finishing).toEqual(on);
  expect(anyMachineMenuRow(finishing)).toBe(false);
  // A failed move: its reason and Retry, not a second Move to Cloud.
  expect(machineMenuRows({ ...base, move: { state: "failed", canCancel: false, canRetry: true } })).toEqual({
    ...on,
    failed: true,
    retry: true,
  });
  // One that cannot be retried: the reason, and Move to Cloud again.
  expect(machineMenuRows({ ...base, move: { state: "failed", canCancel: false, canRetry: false } })).toEqual({
    ...on,
    failed: true,
    toCloud: true,
  });
  // On Cloud: a device to go to, or one line saying there is none.
  const cloud = { ...base, onCloud: true, canMoveToCloud: false };
  expect(machineMenuRows({ ...cloud, canBringBack: true })).toEqual({ ...on, devices: true });
  expect(machineMenuRows({ ...cloud, devices: 3 })).toEqual({ ...on, devices: true });
  expect(machineMenuRows(cloud)).toEqual({ ...on, nowhere: true });
  expect(anyMachineMenuRow(machineMenuRows(cloud))).toBe(true);
  // A finished or cancelled move draws as no move.
  expect(machineMenuRows({ ...base, move: { state: "live", canCancel: false, canRetry: false } })).toEqual({
    ...on,
    toCloud: true,
  });
});

test("Cancel names where the move goes, never the machine the chat is leaving, and never a raw id", () => {
  expect(moveDestinationName({ to: "atlas-box", direction: "toCloud" }, "Studio", "Cloud")).toBe("atlas-box");
  // The Cloud machine's raw id: Cloud, not this Mac (the chat's current machine).
  expect(moveDestinationName({ to: "chat-9e1847ba4db343bc", direction: "toCloud" }, "Studio", "Cloud")).toBe("Cloud");
  expect(moveDestinationName({ to: "", direction: "toCloud" }, "Studio", "Cloud")).toBe("Cloud");
  // Coming back: this Mac by name when the move carries none.
  expect(moveDestinationName({ to: "", direction: "toLocal" }, "Studio", "Cloud")).toBe("Studio");
  expect(moveDestinationName({ to: "Studio", direction: "toLocal" }, "Laptop", "Cloud")).toBe("Studio");
});

test("finishing moves hide Cancel, and status-only moves/failures drive menu rows", () => {
  const on = { cancel: false, toCloud: false, devices: false, nowhere: false, failed: false, retry: false };
  const base = { onCloud: false, move: undefined, canMoveToCloud: true, canBringBack: false, devices: 0 };
  // A move marked finishing cannot be cancelled even if canCancel is still true.
  expect(
    machineMenuRows({ ...base, move: { state: "moving", canCancel: true, finishing: true, canRetry: false } }),
  ).toEqual(on);
  // Status-only moving (without place.move) still blocks starting another move and offers Cancel when cancellable.
  expect(
    machineMenuRows({
      ...base,
      status: {
        session_id: "s",
        home: "this_mac",
        phase: "moving",
        move: { direction: "to_cloud", cancellable: true },
        size: { mode: "auto" },
        sleep: { mode: "auto" },
      },
    }),
  ).toEqual({ ...on, cancel: true });
  // Status-only move_failed (without place.move) shows the failed line and Retry, not Move to Cloud.
  expect(
    machineMenuRows({
      ...base,
      status: {
        session_id: "s",
        home: "this_mac",
        phase: "move_failed",
        size: { mode: "auto" },
        sleep: { mode: "auto" },
      },
    }),
  ).toEqual({ ...on, failed: true, retry: true });
});

test("otherMoveTargets excludes local and the current machine case-insensitively", () => {
  const targets = [
    { id: "local", label: "Studio", kind: "local" as const },
    { id: "vm-1", label: "Atlas-Box", kind: "cloud" as const },
    { id: "vm-2", label: "gpu-box", kind: "cloud" as const },
    { id: "atlas-box", label: "Friendly", kind: "cloud" as const },
  ];
  expect(otherMoveTargets(targets, { kind: "cloud", name: "atlas-box" }).map((t) => t.id)).toEqual(["vm-2"]);
  expect(otherMoveTargets(targets, { kind: "cloud" }, "ATLAS-BOX").map((t) => t.id)).toEqual(["vm-2"]);
});

// The one table Rust's `machine_chip` runs too (cmux-cloud-start-core machine_chip_tests.rs): the composer chip and
// Session Info's machine row draw machineChipStatus, so neither can drift from Rust or from the other.
type ChipCase = {
  facts: { move?: NonNullable<MoveView["chipState"]>; phase?: string; movingToMac?: boolean; stage?: string };
  state: string;
  dot: string;
};
const CASES: ChipCase[] = JSON.parse(
  readFileSync(
    fileURLToPath(
      new URL("../../../../../cmux-tui/crates/cmux-cloud-start-core/src/machine_chip_cases.json", import.meta.url),
    ),
    "utf8",
  ),
).cases;

function placeFor(facts: ChipCase["facts"]): PlaceState | undefined {
  return placeOf({
    mode: "cloud",
    at: "cloud",
    ...(facts.move
      ? {
          move: {
            session: "s",
            direction: "toCloud",
            state: facts.move === "failed" || facts.move === "partial" ? "failed" : "moving",
            chipState: facts.move,
            step: "preflight",
            stepIndex: 0,
            stepCount: 8,
          },
        }
      : {}),
    ...(facts.phase
      ? {
          status: {
            session_id: "s",
            home: "cloud",
            phase: facts.phase,
            size: { mode: "auto" },
            sleep: { mode: "auto" },
            ...(facts.movingToMac ? { move: { direction: "to_mac" } } : {}),
          },
        }
      : {}),
  });
}

test("the chip's status is Rust's machine_chip table, case for case (no dot at rest, steady busy, Asleep)", () => {
  expect(CASES.length).toBeGreaterThan(20);
  for (const c of CASES) {
    const got = machineChipStatus(placeFor(c.facts), c.facts.stage);
    expect({ facts: c.facts, state: got.state, dot: got.dot }).toEqual({ facts: c.facts, state: c.state, dot: c.dot });
  }
  expect(machineChipStatus(undefined, "paused").word).toBe("machineCard.asleep");
  expect(machineChipStatus(undefined, "ready").word).toBeUndefined();
});

// Leo's move to Cloud, 2026-12-03: the Cloud machine refused the chat's agent profile ("claude-sr2"). The chip said
// "Partly copied", its menu cut the raw refusal mid-word, and Retry would be refused the same way.
const HARNESS_REFUSAL =
  'Couldn\'t move the chat. acpmux refused the request: transfer.harness: agent "claude-sr2" is not configured here: this machine needs a harness profile named "claude-sr2"';

test("Rust's parsed move: a refused agent profile reads Not moved, red, with no Retry and no raw refusal", () => {
  const place = placeOf({
    mode: "local",
    at: "local",
    move: {
      ...MOVE,
      to: "Cloud Machine 5",
      state: "failed",
      step: "carry",
      stepIndex: 4,
      chipState: "notMoved",
      reason: HARNESS_REFUSAL,
      failure: { cause: "agentNotOnTarget", code: "transfer.harness", agent: "claude-sr2" },
      canRetry: false,
    },
  });
  const state = machineChipState(place);
  expect(state).toBe("notMoved");
  expect(machineChipDot(state)).toBe("error");
  const rows = machineMenuRows({
    onCloud: false,
    move: place?.move,
    canMoveToCloud: true,
    canBringBack: false,
    devices: 0,
  });
  expect(rows.failed).toBe(true);
  expect(rows.retry).toBe(false);
  const move = place?.move;
  if (!move) throw new Error("no move");
  expect(failedLines(move, { thisMac: "Studio", cloud: "Cloud" })).toEqual({
    headline: { key: "machineChip.notMoved.agent", params: { machine: "Cloud Machine 5" } },
    detail: {
      key: "machineChip.notMoved.agentDetail",
      params: { agent: "claude-sr2", machine: "Cloud Machine 5", from: "Studio" },
    },
  });
  const text = failedText(move, (key, values) => `${key}${JSON.stringify(values ?? {})}`, "Studio");
  expect(text).not.toContain("transfer.harness");
  expect(text).not.toContain("acpmux refused");
});

test("another refusal says the far side's own words; an older app's bare reason is shown as before", () => {
  const refused = {
    ...MOVE,
    state: "failed" as const,
    from: "",
    reason: "x",
    failure: { cause: "refused" as const, said: "the chat is mid-turn" },
  };
  expect(failedLines(refused, { thisMac: "Studio", cloud: "Cloud" }).detail).toEqual({
    key: "machineChip.notMoved.said",
    params: { said: "the chat is mid-turn", from: "Studio" },
  });
  const old = { ...MOVE, state: "failed" as const, reason: "The connection dropped" };
  expect(failedLines(old, { thisMac: "Studio", cloud: "Cloud" })).toEqual({
    headline: { key: "machineChip.lastFailed", params: { reason: "The connection dropped" } },
  });
});
