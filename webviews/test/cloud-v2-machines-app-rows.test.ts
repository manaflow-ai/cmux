// The composer can pick a newly created Cloud v2 machine before the bridge refreshes.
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

const classicRows = [
  { id: "vm_1", name: "classic", stage: "ready", provider: "cloud-classic" },
  { id: "vm_2", name: "legacy", stage: "paused", classic: true },
];

test("the composer excludes Classic machines even when only the app answers", () => {
  const local = { id: "v1", name: "existing", stage: "ready" };
  expect(cloudMachinesFromReply({ signedIn: true, loaded: true, machines: [...classicRows, local] })).toEqual([local]);
});

test("Classic machines never enter the bridge list or become chat destinations", async () => {
  const list = call(classicRows);
  const rows = cloudMachinesFromReply(await list("cloudMachine.list", {}));
  expect(rows).toEqual([{ id: "m_1", name: "paint", stage: "ready", size }]);
  for (const row of classicRows) expect(isCloudV2Machine(row.id)).toBe(false);
  expect(withAppRows([], { signedIn: true, loaded: true, machines: classicRows })).toEqual([]);
});

test("a row with no provider is an older app's and is left out", () => {
  const app = { signedIn: true, loaded: true };
  expect(withAppRows([], { ...app, machines: [{ id: "v1", name: "old", stage: "ready" }] })).toEqual([]);
  expect(withAppRows([], undefined)).toEqual([]);
  expect(withAppRows([], { ...app, machines: [{ id: "m_2", stage: "ready", provider: "cloud-v2" }] })).toEqual([]);
});
