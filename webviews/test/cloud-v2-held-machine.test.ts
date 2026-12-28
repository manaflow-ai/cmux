// New Cloud Workspace (the app's `newCloudWorkspace`, Cmd-Y) opens a chat whose handshake picks Cloud and names the
// Cloud v2 machine (`pickCloudMachine`). The machine is held until the page takes its Cloud pick, then it is the next
// Cloud v2 start's machine, as a pick of it in the machine list would be; a dropped pick leaves no machine picked.
import { afterEach, expect, test } from "bun:test";
import {
  dropHeldCloudV2Machine,
  holdCloudV2Machine,
  takeHeldCloudV2Machine,
} from "../src/agent-session/acpmux/cloudV2HeldMachine";
import { cloudV2MachinePick, resetCloudV2MachinesForTest } from "../src/agent-session/acpmux/cloudV2Machines";

afterEach(() => {
  dropHeldCloudV2Machine();
  resetCloudV2MachinesForTest();
});

test("a held machine becomes the Cloud v2 start's machine once the Cloud pick is taken", () => {
  expect(holdCloudV2Machine({ id: "m_1", name: "machine-1" })).toBe(true);
  expect(cloudV2MachinePick()).toBeUndefined();
  takeHeldCloudV2Machine();
  expect(cloudV2MachinePick()).toEqual({ id: "m_1", name: "machine-1" });
});

test("it is taken once", () => {
  holdCloudV2Machine({ id: "m_1", name: "machine-1" });
  takeHeldCloudV2Machine();
  resetCloudV2MachinesForTest();
  takeHeldCloudV2Machine();
  expect(cloudV2MachinePick()).toBeUndefined();
});

test("a dropped Cloud pick picks no machine", () => {
  holdCloudV2Machine({ id: "m_1", name: "machine-1" });
  dropHeldCloudV2Machine();
  takeHeldCloudV2Machine();
  expect(cloudV2MachinePick()).toBeUndefined();
});

test("a handshake without a machine, or with a malformed one, holds nothing", () => {
  for (const value of [undefined, null, {}, { id: "m_1" }, { id: "", name: "x" }, { id: 3, name: "x" }, "m_1"]) {
    expect(holdCloudV2Machine(value)).toBe(false);
    takeHeldCloudV2Machine();
    expect(cloudV2MachinePick()).toBeUndefined();
  }
});
