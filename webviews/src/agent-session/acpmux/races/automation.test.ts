import { expect, test } from "bun:test";
import { raceState, startRace, type AutomationHost } from "../automation";
import { emptySnapshot } from "../snapshotCache";
import type { AcpmuxSnapshot } from "../model";
import { fixtureRaceClient, raceFixture } from "./fixtures";
import type { RaceClient, RaceRecord, RaceStart } from "./model";

const input: RaceStart = {
  parent: raceFixture.parent,
  prompt: "Compare two approaches",
  candidates: [
    { harness: "codex", model: "sol" },
    { harness: "codex", model: "astra" },
  ],
  reviewer: { harness: "codex", model: "sol", effort: "high" },
};
function setup(overrides: Partial<RaceClient> = {}) {
  const snapshot: AcpmuxSnapshot = {
    ...emptySnapshot(),
    sessionId: raceFixture.parent,
    catalog: [{ id: "codex", name: "Codex", models: [{ id: "sol" }, { id: "astra" }] }],
  };
  const opened: RaceRecord[] = [];
  const client = { ...fixtureRaceClient(raceFixture), ...overrides };
  const host: AutomationHost = {
    snapshot: () => snapshot,
    raceClient: () => client,
    openRace: (race) => opened.push(race),
    call: async () => {
      throw new Error("race automation must use its typed client");
    },
    selectSession: () => undefined,
    openDiff: () => undefined,
  };
  return { host, snapshot, opened };
}

test("race launch resolves offered model identities and passes reviewer effort", async () => {
  let request: RaceStart | undefined;
  const { host, opened } = setup({
    startRace: async (next) => {
      request = next;
      return raceFixture;
    },
  });
  expect(await startRace(host, input)).toEqual({ race: raceFixture });
  expect(request).toEqual(input);
  expect(opened).toEqual([raceFixture]);
});

test("unoffered and ambiguous targets never start an agent", async () => {
  let starts = 0;
  const { host, snapshot } = setup({
    startRace: async () => {
      starts++;
      return raceFixture;
    },
  });
  expect(await startRace(host, { ...input, reviewer: { harness: "codex" } })).toHaveProperty("error");
  expect(await startRace(host, { ...input, reviewer: { harness: "missing" } })).toHaveProperty("error");
  snapshot.catalog[0]!.models[0]!.unavailable = "offline";
  expect(await startRace(host, input)).toHaveProperty("error");
  expect(starts).toBe(0);
});

test("a launch completing after a session switch cannot open in the new chat", async () => {
  let resolve!: (race: RaceRecord) => void;
  const { host, snapshot, opened } = setup({
    startRace: () =>
      new Promise((done) => {
        resolve = done;
      }),
  });
  const pending = startRace(host, input);
  snapshot.sessionId = "other-parent";
  resolve(raceFixture);
  expect(await pending).toEqual({ race: raceFixture, error: "the current session changed while starting the race" });
  expect(opened).toEqual([]);
});

test("race wait subscribes before fetching and cleans up an event completed during the first read", async () => {
  let listener: ((race: RaceRecord) => void) | undefined;
  let reads = 0;
  let removed = 0;
  const { host } = setup({
    watchRaces: (next) => {
      listener = next;
      return () => {
        removed++;
      };
    },
    getRace: async () => {
      expect(listener).toBeDefined();
      if (++reads === 1) {
        listener!(raceFixture);
        return { ...raceFixture, state: "running" };
      }
      return raceFixture;
    },
    getRaceStats: async () => ({ completed: 1 }),
  });
  expect(await raceState(host, raceFixture.id, 100)).toEqual({ race: raceFixture, stats: { completed: 1 } });
  expect(reads).toBe(2);
  expect(removed).toBe(1);
});

test("an unfinished race times out with a record and removes its subscription", async () => {
  let removed = 0;
  const running: RaceRecord = { ...raceFixture, state: "running" };
  const { host } = setup({
    watchRaces: () => () => {
      removed++;
    },
    getRace: async () => running,
  });
  expect(await raceState(host, raceFixture.id, 1)).toEqual({ race: running, stats: {}, timedOut: true });
  expect(removed).toBe(1);
});

test("failed race reads clean up and a switched parent never returns old stats", async () => {
  let removed = 0;
  const { host } = setup({
    watchRaces: () => () => {
      removed++;
    },
    getRace: async () => {
      throw new Error("disconnected");
    },
  });
  await expect(raceState(host, raceFixture.id, 100)).rejects.toThrow("disconnected");
  expect(removed).toBe(1);
  const other = setup({
    getRaceStats: async () => {
      other.snapshot.sessionId = "other-parent";
      return {};
    },
  });
  expect(await raceState(other.host, raceFixture.id)).toEqual({
    error: "the page session changed while reading race stats",
  });
});
