import { expect, test } from "bun:test";
import { machineList, type MachineClient } from "../apps/cmux-bridge/src/machines.ts";

const base: MachineClient = { machines: async () => [], threads: async () => [], machineAction: async () => ({}) };

test("the machine list carries the sizes the backend offers, for the page's size menu", async () => {
  const list = await machineList({
    ...base,
    call: async <T>() => ({ sizes: [{ id: "sm", vcpu: 2, allowed: true }, { id: "xl", vcpu: 16, allowed: false }] }) as T,
  });
  expect(list).toEqual({ machines: [], sizes: [{ id: "sm", allowed: true }, { id: "xl", allowed: false }] });
});

test("a backend that says no capabilities leaves the list as it was", async () => {
  expect(await machineList(base)).toEqual({ machines: [] });
  const failing = { ...base, call: async () => Promise.reject(new Error("404")) } as MachineClient;
  expect(await machineList(failing)).toEqual({ machines: [] });
});

test("the machine list carries the included models the backend says, so a picker lists them without a press", async () => {
  const inference = { state: "included", tier: "zdr", offer: [{ id: "particle-1", agent: "claude", model: "particle-ai/particle-1" }] };
  const list = await machineList({ ...base, call: async <T>() => ({ inference }) as T });
  expect(list).toEqual({ machines: [], inference });
});
