import { afterEach, expect, test } from "bun:test";
import { setExperimentSwitches } from "../../experiments/switches";
import { sessionMachineMoves } from "./machine/sessionMachineMoves";
import {
  cloudV2MoveOf,
  cloudV2MoveReason,
  cloudV2Mover,
  cloudV2PlaceOf,
  cloudV2PlaceState,
  cloudV2Retry,
  cloudV2SetMode,
  resetCloudV2Place,
  setCloudV2Chat,
  setCloudV2Move,
  setCloudV2Mover,
  type CloudV2Mover,
} from "./cloudV2Place";

afterEach(() => {
  resetCloudV2Place();
  setExperimentSwitches({});
});

function mover(over: Partial<CloudV2Mover> = {}) {
  const moved: [string, string][] = [];
  const policies: [string, string][] = [];
  setCloudV2Mover({
    on: () => true,
    move: async (kind, session) => {
      moved.push([kind, session]);
      return true;
    },
    policy: async (session, policy) => void policies.push([session, policy]),
    ...over,
  });
  return { moved, policies };
}

test("off: no mover answers, and a pick or a Retry is the app's", async () => {
  expect(cloudV2Mover()).toBeUndefined();
  expect(await cloudV2SetMode("c1", "cloud")).toBe(false);
  expect(await cloudV2Retry("c1")).toBe(false);
  // A mover whose Cloud v2 is off (the catalog lists no bridge) is no mover.
  mover({ on: () => false });
  expect(cloudV2Mover()).toBeUndefined();
  expect(await cloudV2SetMode("c1", "cloud")).toBe(false);
});

test("Cloud release off blocks bridge place and retry operations", async () => {
  const { moved } = mover();
  setExperimentSwitches({ cloudRelease: false });
  setCloudV2Chat("c1", { onBridge: false });
  setCloudV2Move("c1", { kind: "move", state: "failed", startedMs: 1 });
  expect(await cloudV2SetMode("c1", "cloud")).toBe(false);
  expect(await cloudV2Retry("c1")).toBe(false);
  expect(moved).toEqual([]);
});

test("a conflict reads as the bridge's words and its files, the first few by name and the rest as a count", () => {
  expect(cloudV2MoveReason({ message: "The folder changed here.", files: ["a.txt", "src/b.ts"] })).toBe(
    "The folder changed here: a.txt, src/b.ts",
  );
  const many = ["1", "2", "3", "4", "5", "6", "7", "8"];
  expect(cloudV2MoveReason({ message: "The folder changed here:", files: many })).toBe(
    "The folder changed here: 1, 2, 3, 4, 5 +3",
  );
  expect(cloudV2MoveReason({ message: "a turn is running in this chat" })).toBe("a turn is running in this chat");
  expect(cloudV2MoveReason({})).toBeUndefined();
});

test("a chat of this computer offers Local and Cloud, never the app's Cloud gate nor AutoCloud", () => {
  const appPlace = {
    mode: "auto",
    at: "local",
    modes: ["local", "auto", "cloud"],
    blocked: { why: "plan" },
  } as unknown as Parameters<typeof cloudV2PlaceState>[0];
  const place = cloudV2PlaceState(appPlace, "c1", { onBridge: false }, undefined, { lab: true });
  expect(place).toEqual({ mode: "local", at: "local", modes: ["local", "cloud"] });
  // A chat the page has not seen yet reads the same.
  expect(cloudV2PlaceState(undefined, "c1", undefined, undefined, { lab: false })?.modes).toEqual(["local", "cloud"]);
});

test("a bridge chat is in Cloud; only one with a face here offers the way back, AutoCloud behind its lab", () => {
  // Started in Cloud: it stays there, so nothing is offered.
  expect(cloudV2PlaceState(undefined, "b1", { onBridge: true }, undefined, { lab: true })).toEqual({
    mode: "cloud",
    at: "cloud",
    modes: [],
  });
  const moved = { onBridge: true, moved: { place: "cloud", policy: "cloud" } } as const;
  expect(cloudV2PlaceState(undefined, "b1", moved, undefined, { lab: false })?.modes).toEqual(["local", "cloud"]);
  expect(cloudV2PlaceState(undefined, "b1", moved, undefined, { lab: true })?.modes).toEqual([
    "local",
    "cloud",
    "auto",
  ]);
  // AutoCloud set while the lab is off reads as where the chat runs, never as a choice the menu does not list.
  const auto = { onBridge: true, moved: { place: "local", policy: "auto" } } as const;
  expect(cloudV2PlaceState(undefined, "b1", auto, undefined, { lab: false })).toMatchObject({
    mode: "local",
    at: "local",
  });
  expect(cloudV2PlaceState(undefined, "b1", auto, undefined, { lab: true })?.mode).toBe("auto");
});

test("the page's move is the row's move: running with no Cancel, failed with its reason and Retry", () => {
  const running = cloudV2PlaceState(
    undefined,
    "c1",
    { onBridge: false },
    { kind: "move", state: "moving", startedMs: 1000 },
    { lab: false, now: 4000 },
  )?.move;
  expect(running).toMatchObject({
    session: "c1",
    direction: "toCloud",
    state: "moving",
    elapsedMs: 3000,
    canCancel: false,
    canRetry: false,
  });
  const failed = cloudV2PlaceState(
    undefined,
    "b1",
    { onBridge: true, moved: { place: "cloud", policy: "cloud" } },
    {
      kind: "bringBack",
      state: "failed",
      startedMs: 1000,
      code: "conflict",
      message: "The folder changed here.",
      files: ["a.txt"],
    },
    { lab: false, now: 2000 },
  )?.move;
  expect(failed).toMatchObject({
    direction: "toLocal",
    state: "failed",
    reason: "The folder changed here: a.txt",
    canRetry: true,
  });
});

test("a pick is the bridge's move: Cloud moves, Local brings back, Auto is a moved chat's policy", async () => {
  const { moved, policies } = mover();
  setCloudV2Chat("c1", { onBridge: false });
  expect(await cloudV2SetMode("c1", "cloud")).toBe(true);
  expect(moved).toEqual([["move", "c1"]]);
  // AutoCloud of a chat the bridge has not moved is not the bridge's: the app is asked.
  expect(await cloudV2SetMode("c1", "auto")).toBe(false);

  setCloudV2Chat("b1", { onBridge: true, moved: { place: "cloud", policy: "cloud" } });
  expect(await cloudV2SetMode("b1", "local")).toBe(true);
  expect(moved.at(-1)).toEqual(["bringBack", "b1"]);
  expect(await cloudV2SetMode("b1", "auto")).toBe(true);
  expect(policies).toEqual([["b1", "auto"]]);

  // Leaving AutoCloud: the policy first. Local is the bridge's own bring-back; Cloud from here is then the move.
  setCloudV2Chat("b1", { onBridge: true, moved: { place: "local", policy: "auto" } });
  moved.length = 0;
  expect(await cloudV2SetMode("b1", "local")).toBe(true);
  expect(policies.at(-1)).toEqual(["b1", "here"]);
  expect(moved).toEqual([]);
  expect(await cloudV2SetMode("b1", "cloud")).toBe(true);
  expect(policies.at(-1)).toEqual(["b1", "cloud"]);
  expect(moved).toEqual([["move", "b1"]]);
});

test("Retry runs the failed move again, and only a failed one", async () => {
  const { moved } = mover();
  setCloudV2Move("b1", { kind: "bringBack", state: "moving", startedMs: 1 });
  expect(await cloudV2Retry("b1")).toBe(false);
  setCloudV2Move("b1", { kind: "bringBack", state: "failed", startedMs: 1, message: "no" });
  expect(await cloudV2Retry("b1")).toBe(true);
  expect(moved).toEqual([["bringBack", "b1"]]);
  setCloudV2Move("b1", undefined);
  expect(cloudV2MoveOf("b1")).toBeUndefined();
  expect(await cloudV2Retry("b1")).toBe(false);
});

test("the machine row's move asks the bridge first, and the app only for a move that is not the bridge's", async () => {
  const app: unknown[] = [];
  const call = async (method: string, params: Record<string, unknown>) => void app.push([method, params.id]);
  // Off: the app is asked at once, as before.
  sessionMachineMoves("c1", undefined, call).move("move");
  expect(app).toEqual([["action.run", "cloudMove"]]);
  app.length = 0;

  const { moved } = mover();
  sessionMachineMoves("c1", undefined, call).move("move");
  await Promise.resolve();
  await Promise.resolve();
  expect(moved).toEqual([["move", "c1"]]);
  expect(app).toEqual([]);

  // The app's own Cloud chat (not on the bridge): the bridge declines and the app's Bring Back runs.
  mover({ move: async () => false });
  sessionMachineMoves("v1-chat", undefined, call).move("bringBack");
  await Promise.resolve();
  await Promise.resolve();
  expect(app).toEqual([["action.run", "cloudBringBack"]]);
});

test("Cloud release off blocks Cloud transfers but keeps direct machine transfers", () => {
  setExperimentSwitches({ cloudRelease: false });
  const app: unknown[] = [];
  const call = async (method: string, params: Record<string, unknown>) => void app.push([method, params]);
  const cloudMoves = sessionMachineMoves("c1", undefined, call, "cloud");
  cloudMoves.move("move");
  cloudMoves.move("bringBack");
  cloudMoves.moveTo("local", "local");
  cloudMoves.moveTo("ssh-1", "ssh");

  const localMoves = sessionMachineMoves("l1", undefined, call, "local");
  localMoves.moveTo("cloud-1", "cloud");
  localMoves.moveTo("ssh-2", "ssh");

  expect(app).toEqual([
    ["pane.moveToMachine", { machine: "ssh-1", session: "c1" }],
    ["pane.moveToMachine", { machine: "ssh-2", session: "l1" }],
  ]);
});

test("a chat its caller knows is the bridge's never reads the app's place", () => {
  resetCloudV2Place();
  const appPlace = { mode: "local", at: "local", modes: ["local", "auto", "cloud"] } as unknown as Parameters<
    typeof cloudV2PlaceOf
  >[0];
  // Nothing told to this module (no mover, no chat): the app's place for a chat of this computer...
  expect(cloudV2PlaceOf(appPlace, "b1", false)).toBe(appPlace);
  // ...and Cloud, with nothing to pick, for one the caller says is the bridge's.
  expect(cloudV2PlaceOf(appPlace, "b1", false, { onBridge: true })).toEqual({ mode: "cloud", at: "cloud", modes: [] });
  // The bridge's word of a moved chat rides along.
  expect(
    cloudV2PlaceOf(appPlace, "b1", false, { onBridge: true, moved: { place: "local", policy: "here" } }),
  ).toMatchObject({ mode: "local", at: "local", modes: ["local", "cloud"] });
});
