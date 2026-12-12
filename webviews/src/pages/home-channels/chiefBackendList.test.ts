// The Chief's Harness menu lists every harness the model picker does (#79893): before, it kept only
// harnesses Settings > Models had a signed-in connection for, so the person's own (claude-sr2,
// muse-code, unii) never showed. chiefBackendList.fixture.json is shared with the Home popover's
// Swift port (HomeChiefBackendListTests.swift), so the three lists cannot drift apart.
import { expect, test } from "bun:test";
import { readMachineHarnesses } from "../../agent-session/acpmux/machineHarnesses";
import fixture from "./chiefBackendList.fixture.json";
import { parseBackends } from "./chiefEditing";

const backends = () => parseBackends({ harnesses: fixture.answer, models: { harnesses: [] } });

test("the Chief's Harness menu lists the person's own harnesses, default first", () => {
  expect(backends().map((backend) => backend.id)).toEqual(fixture.chiefBackends);
  expect(backends().find((backend) => backend.id === "particle")?.name).toBe("Particle-1");
});

test("the Chief's Harness menu is the model picker's agents less only what a Chief cannot run on", () => {
  const picker = readMachineHarnesses(fixture.answer);
  expect(picker).toBeDefined();
  const chief = new Set(backends().map((backend) => backend.id));
  for (const id of chief) expect(picker?.ids.has(id)).toBe(true);
  expect([...(picker?.ids ?? [])].filter((id) => !chief.has(id)).sort()).toEqual([...fixture.pickerOnly].sort());
});
