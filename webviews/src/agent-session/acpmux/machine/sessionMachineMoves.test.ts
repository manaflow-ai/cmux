// Session Info's machine row as a menu (sessionMachineMoves.ts `deviceEntries`, `sessionInfoMachineMenu`). Leo,
// 2026-12-15: "ok but the machine menu since cloud is feature flagged for now it should be like... it'd act like a fork
// button, right? so it entails more correctness". Each rule has its test: Cloud and AutoCloud only with `cloudRelease`
// on, a Mac row says Move to and moves, mid-turn nothing moves and the menu says why, an offline Mac's refusal is said,
// one move at a time, where the chat runs is checked and does nothing, and with nothing to pick the row stays plain.
import { afterEach, expect, test } from "bun:test";
import { setExperimentSwitches } from "../../../experiments/switches";
import type { HeaderMoveTarget } from "../header/headerState";
import { translate as t } from "../i18n";
import { NativeError } from "../nativeError";
import type { MachineChipActions, MachineChoices } from "./MachineChip";
import { deviceEntries, sessionInfoMachineMenu, sessionMachineMoves } from "./sessionMachineMoves";

afterEach(() => setExperimentSwitches({}));

const TARGETS: HeaderMoveTarget[] = [
  { id: "local", label: "", kind: "local" },
  { id: "studio-mac", label: "studio-mac", kind: "ssh" },
  { id: "vm-1", label: "Medium", kind: "cloud" },
];

function recorder() {
  const ran: string[] = [];
  const actions: MachineChipActions = {
    move: (kind) => ran.push(`move:${kind}`),
    moveTo: (id) => ran.push(`moveTo:${id}`),
    cancel: () => ran.push("cancel"),
    retry: () => ran.push("retry"),
  };
  return { ran, actions };
}

const CHOICES = (pin: MachineChoices["pin"], setPin: (pin: MachineChoices["pin"]) => void): MachineChoices => ({
  modes: ["local", "auto", "cloud"],
  pin,
  setPin,
});

function menu(over: Partial<Parameters<typeof sessionInfoMachineMenu>[0]> = {}) {
  const { ran, actions } = recorder();
  const entries = sessionInfoMachineMenu(
    {
      place: undefined,
      where: { kind: "local" },
      name: "laptop-mac",
      localName: "laptop-mac",
      targets: TARGETS,
      moves: ["cloudMove"],
      moveReasons: {},
      working: false,
      actions,
      choices: CHOICES("local", (pin) => ran.push(`pin:${pin}`)),
      ...over,
    },
    t,
  );
  return { entries, ran };
}

test("a chat on this Mac lists the other Macs, not Cloud, each as Move to, and a pick moves it there", () => {
  const moved: string[] = [];
  const rows = deviceEntries(
    { targets: TARGETS, where: { kind: "local" }, name: "laptop-mac" },
    { moveTo: (id) => moved.push(id) },
    false,
    "laptop-mac",
    t,
  );
  expect(rows.map((row) => row.label)).toEqual(["laptop-mac", t("machineRow.moveTo", { machine: "studio-mac" })]);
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
  expect(rows.map((row) => row.label)).toEqual(["studio-mac", t("machineRow.moveTo", { machine: "laptop-mac" })]);
  rows[1]?.run();
  expect(moved).toEqual(["local"]);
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

test("Cloud flag off: only the person's Macs, no Move to Cloud, no Local / AutoCloud / Cloud choices", () => {
  setExperimentSwitches({ cloudRelease: false });
  const { entries, ran } = menu();
  expect(entries?.map((entry) => entry.id)).toEqual(["device:here", "device:studio-mac"]);
  expect(entries?.map((entry) => entry.label)).toEqual([
    "laptop-mac",
    t("machineRow.moveTo", { machine: "studio-mac" }),
  ]);
  entries?.[1]?.run();
  expect(ran).toEqual(["moveTo:studio-mac"]);
});

test("Cloud flag off, a Cloud machine in the targets is still never a row", () => {
  setExperimentSwitches({ cloudRelease: false });
  const { entries } = menu({ targets: [TARGETS[2]!] });
  expect(entries).toBeUndefined();
});

test("Cloud flag on: Move to Cloud and the AutoCloud choices join the Macs, read from the same flag", () => {
  setExperimentSwitches({ cloudRelease: true });
  const { entries, ran } = menu();
  const ids = entries?.map((entry) => entry.id) ?? [];
  expect(ids).toContain("device:studio-mac");
  expect(ids).toContain("place:auto");
  expect(ids).toContain("place:cloud");
  entries?.find((entry) => entry.id === "place:auto")?.run();
  expect(ran).toEqual(["pin:auto"]);
});

test("the chat's own machine and own place are shown checked, are no action, and picking them does nothing", () => {
  setExperimentSwitches({ cloudRelease: true });
  const { entries, ran } = menu();
  const here = entries?.find((entry) => entry.id === "device:here");
  const ownPlace = entries?.find((entry) => entry.id === "place:local");
  expect(here).toMatchObject({ checked: true, disabled: true });
  expect(ownPlace).toMatchObject({ checked: true, disabled: true });
  here?.run();
  ownPlace?.run();
  expect(ran).toEqual([]);
});

test("mid-turn every move is greyed under a line saying why, and a pick does nothing", () => {
  for (const cloudRelease of [false, true]) {
    setExperimentSwitches({ cloudRelease });
    const { entries, ran } = menu({ working: true });
    expect(entries?.[0]).toMatchObject({ id: "busy", label: t("machineRow.waitForTurn"), disabled: true });
    const moves = entries?.filter((entry) => entry.id !== "busy" && entry.id !== "device:here") ?? [];
    expect(moves.length).toBeGreaterThan(0);
    for (const entry of moves) {
      expect(entry.disabled).toBe(true);
      entry.run();
    }
    expect(ran).toEqual([]);
  }
});

test("between turns the same menu moves again, with no reason line", () => {
  setExperimentSwitches({ cloudRelease: false });
  const { entries } = menu({ working: false });
  expect(entries?.some((entry) => entry.id === "busy")).toBe(false);
  expect(entries?.find((entry) => entry.id === "device:studio-mac")?.disabled).toBeUndefined();
});

test("nothing to pick (no other Mac, Cloud off): no menu, the row stays a plain label", () => {
  setExperimentSwitches({ cloudRelease: false });
  expect(menu({ targets: [] }).entries).toBeUndefined();
  // Mid-turn too: a reason line alone is not a menu.
  expect(menu({ targets: [], working: true }).entries).toBeUndefined();
});

test("a Cloud chat with Cloud off moves nowhere from here: plain row", () => {
  setExperimentSwitches({ cloudRelease: false });
  expect(menu({ where: { kind: "cloud", name: "vm-1" }, name: "Medium" }).entries).toBeUndefined();
});

test("a Mac the app reports as refusing is greyed with the reason on its row, and a pick does nothing", () => {
  setExperimentSwitches({ cloudRelease: false });
  const reason = "Sign in to Claude on studio-mac first";
  const { entries, ran } = menu({ targets: [{ id: "studio-mac", label: "studio-mac", kind: "ssh", reason }] });
  const row = entries?.find((entry) => entry.id === "device:studio-mac");
  expect(row).toMatchObject({
    disabled: true,
    label: `${t("machineRow.moveTo", { machine: "studio-mac" })} · ${reason}`,
  });
  row?.run();
  expect(ran).toEqual([]);
});

test("an offline target: the move is refused and the app's reason is said, the chat stays", async () => {
  const said: string[] = [];
  const reason = "Can't reach studio-mac.";
  const calls: string[] = [];
  const moves = sessionMachineMoves(
    "chat-offline",
    (text) => said.push(text),
    async (method) => {
      calls.push(method);
      throw new NativeError({ code: "unavailable", userMessage: reason, details: { reason }, origin: "native" });
    },
  );
  moves.moveTo("studio-mac");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(calls).toEqual(["pane.moveToMachine"]);
  expect(said).toEqual([reason]);
});

test("one writer: a second pick before the first move's reply is refused and said", async () => {
  const said: string[] = [];
  const calls: unknown[] = [];
  let answer: (() => void) | undefined;
  const moves = sessionMachineMoves(
    "chat-twice",
    (text) => said.push(text),
    (_method, params) => {
      calls.push(params);
      return new Promise<void>((resolve) => (answer = resolve));
    },
  );
  moves.moveTo("studio-mac");
  moves.moveTo("other-mac");
  expect(calls).toEqual([{ machine: "studio-mac", session: "chat-twice" }]);
  expect(said).toEqual([t("machineRow.moveInFlight")]);
  answer?.();
  await new Promise((resolve) => setTimeout(resolve, 0));
  // Once the first is answered (the app's `place` now says where it is), a later pick goes.
  moves.moveTo("other-mac");
  expect(calls).toHaveLength(2);
});
