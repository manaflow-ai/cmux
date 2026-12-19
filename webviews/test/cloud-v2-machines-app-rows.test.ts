// The app's `cloudMachine.list` now lists the person's Cloud v2 machines itself (each row with its `provider`), so a
// machine New Cloud Machine (Shift-Cmd-Y) just made shows in the composer before the bridge's list is read again, and a
// machine of another provider (a classic Cloud VM) stays in the list beside the bridge's rows. The bridge's row wins for
// a machine both list; a row with no provider (an older app's) is replaced by the bridge's list, as before.
import { beforeEach, expect, test } from "bun:test";
import { cloudMachinesFromReply } from "../src/agent-session/acpmux/cloudMachines";
import {
  cloudV2MachinesCall,
  isCloudV2Machine,
  resetCloudV2MachinesForTest,
  withAppRows,
  type CloudV2MachinesPort,
} from "../src/agent-session/acpmux/cloudV2Machines";

beforeEach(() => resetCloudV2MachinesForTest());

const size = { cpu: 2, memoryMb: 4096, diskMb: 20480 };
const paint = { id: "m_1", name: "paint", stage: "ready", size, folders: ["/home/ubuntu/paint"] };
const meta = { "cmux.cloud": { backend: "v2", machines: { machines: [paint] } } };

function call(appMachines: unknown[]) {
  const port: CloudV2MachinesPort = {
    on: () => true,
    told: async (heard) => void heard(meta),
    ask: async () => ({}),
    confirmDelete: () => true,
  };
  return cloudV2MachinesCall(port, async () => ({ signedIn: true, loaded: true, machines: appMachines }));
}

test("a v2 machine the bridge has not listed yet shows from the app's row, and is a v2 machine", async () => {
  const list = call([
    { id: "m_1", name: "paint (app)", stage: "creating", provider: "cloud-v2" },
    { id: "m_9", name: "machine-9", stage: "creating", size, provider: "cloud-v2" },
  ]);
  const rows = cloudMachinesFromReply(await list("cloudMachine.list", {}));
  expect(rows).toEqual([
    { id: "m_1", name: "paint", stage: "ready", size },
    { id: "m_9", name: "machine-9", stage: "creating", size },
  ]);
  expect(isCloudV2Machine("m_9")).toBe(true);
});

test("another provider's machine stays in the list with its provider, and is no v2 machine", async () => {
  const list = call([{ id: "vm_1", name: "classic", stage: "ready", provider: "classic" }]);
  const rows = cloudMachinesFromReply(await list("cloudMachine.list", {}));
  expect(rows).toEqual([
    { id: "m_1", name: "paint", stage: "ready", size },
    { id: "vm_1", name: "classic", stage: "ready", provider: "classic" },
  ]);
  expect(isCloudV2Machine("vm_1")).toBe(false);
});

test("a row with no provider is an older app's and is left out", () => {
  expect(withAppRows([], { machines: [{ id: "v1", name: "old", stage: "ready" }] })).toEqual([]);
  expect(withAppRows([], undefined)).toEqual([]);
  expect(withAppRows([], { machines: [{ id: "m_2", stage: "ready", provider: "cloud-v2" }] })).toEqual([]);
});
