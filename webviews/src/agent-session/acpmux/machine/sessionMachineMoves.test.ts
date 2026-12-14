// Session Info's machine row as a menu of the person's Macs (sessionMachineMoves.ts `deviceEntries`): where the chat
// runs is checked, every other connected Mac is a move, This Mac comes back when the chat runs elsewhere, Cloud is
// never offered here, and with nowhere to go the row stays plain.
import { expect, test } from "bun:test";
import type { HeaderMoveTarget } from "../header/headerState";
import type { Translate } from "../i18n";
import { deviceEntries } from "./sessionMachineMoves";

const t = ((key: string) =>
  key === "place.thisMac" ? "This Mac" : key === "composer.envConnected" ? "Connected" : key) as Translate;
const TARGETS: HeaderMoveTarget[] = [
  { id: "local", label: "", kind: "local" },
  { id: "studio-mac", label: "studio-mac", kind: "ssh" },
  { id: "vm-1", label: "Medium", kind: "cloud" },
];

test("a chat on this Mac lists the other Macs, not Cloud, and a pick moves it there", () => {
  const moved: string[] = [];
  const rows = deviceEntries(
    { targets: TARGETS, where: { kind: "local" }, name: "laptop-mac" },
    { moveTo: (id) => moved.push(id) },
    false,
    "laptop-mac",
    t,
  );
  expect(rows.map((row) => row.label)).toEqual(["laptop-mac", "studio-mac · Connected"]);
  expect(rows[0]).toMatchObject({ checked: true, disabled: true });
  rows[1]?.run();
  expect(moved).toEqual(["studio-mac"]);
});

test("a chat moved to another Mac offers the move back with the same list", () => {
  const moved: string[] = [];
  const rows = deviceEntries(
    { targets: [TARGETS[0]!], where: { kind: "ssh", name: "studio-mac" }, name: "studio-mac" },
    { moveTo: (id) => moved.push(id) },
    false,
    "laptop-mac",
    t,
  );
  expect(rows.map((row) => row.label)).toEqual(["studio-mac", "laptop-mac · Connected"]);
  rows[1]?.run();
  expect(moved).toEqual(["local"]);
});

test("no other Mac: no rows, so the row stays plain", () => {
  expect(
    deviceEntries(
      { targets: [TARGETS[2]!], where: { kind: "local" }, name: "x" },
      { moveTo: () => {} },
      false,
      undefined,
      t,
    ),
  ).toEqual([]);
});

test("a Cloud chat gets no rows: Cloud moves stay off (#76198)", () => {
  expect(
    deviceEntries(
      { targets: TARGETS, where: { kind: "cloud", name: "vm-1" }, name: "Medium" },
      { moveTo: () => {} },
      false,
      undefined,
      t,
    ),
  ).toEqual([]);
});

test("while a move runs, the targets are greyed", () => {
  const rows = deviceEntries(
    { targets: TARGETS, where: { kind: "local" }, name: "x" },
    { moveTo: () => {} },
    true,
    undefined,
    t,
  );
  expect(rows[1]?.disabled).toBe(true);
});
