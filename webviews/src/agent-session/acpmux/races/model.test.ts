import { expect, test } from "bun:test";
import { raceFixture } from "./fixtures";
import { newerRace } from "./model";

test("an equal-timestamp authoritative fetch repairs a missed completion", () => {
  const running = { ...raceFixture, state: "running" as const };
  expect(newerRace(running, raceFixture, true).state).toBe("completed");
});

test("an equal-timestamp fetch preserves a live update received during the read", () => {
  const running = { ...raceFixture, state: "running" as const };
  expect(newerRace(running, raceFixture, true, true).state).toBe("running");
});

test("older fetches cannot overwrite a newer race record", () => {
  expect(
    newerRace(raceFixture, { ...raceFixture, state: "running", updatedAt: raceFixture.updatedAt - 1 }, true).state,
  ).toBe("completed");
});
