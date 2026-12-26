import { expect, test } from "bun:test";
import type { MachineState } from "@cloud-ts/protocol";
import type { CloudClient } from "../packages/client/src/index.ts";
import { EXIT, OpError, Ops } from "../packages/client/src/ops.ts";

// `machines wake` (`resume-machine`) says it worked only for a machine that runs. The server takes a resume of a
// `pausing` machine as nothing to do (control.ts resumeMachine), so the first answer alone proves nothing.

/** A server whose machine reads `states` one after the other, the last one from then on. */
function server(states: MachineState[]) {
  let reads = 0;
  let resumes = 0;
  const machine = (state: MachineState) => ({ id: "m_1", name: "one", size: "sm", state });
  const client = {
    machines: async () => [machine(states[0]!)],
    machineAction: async () => (resumes++, { ok: true }),
    call: async () => ({ machine: machine(states[Math.min(reads++, states.length - 1)]!) }),
  } as unknown as CloudClient;
  return { client, resumes: () => resumes, reads: () => reads };
}

const failure = (s: ReturnType<typeof server>, maxWaitMs?: number) =>
  new Ops(s.client, { maxWaitMs }).machineResume({ machine: "m_1" }).then(
    () => undefined,
    (e) => e as OpError,
  );

test("a resume waits until the machine runs, and does not ask again while it comes up", async () => {
  const s = server(["resuming", "resuming", "ready"]);
  expect(await new Ops(s.client).machineResume({ machine: "m_1" })).toMatchObject({ machine_id: "m_1", state: "ready" });
  expect(s.reads()).toBe(3);
  expect(s.resumes()).toBe(1);
});

test("a machine that runs at the first answer is asked once", async () => {
  const s = server(["busy"]);
  expect(await new Ops(s.client).machineResume({ machine: "m_1" })).toMatchObject({ state: "busy" });
  expect(s.resumes()).toBe(1);
});

test("a resume during a pause is asked again, at most every 5 s", async () => {
  const s = server([...Array<MachineState>(11).fill("pausing"), "resuming", "ready"]);
  expect(await new Ops(s.client).machineResume({ machine: "m_1" })).toMatchObject({ state: "ready" });
  expect(s.reads()).toBe(13);
  expect(s.resumes()).toBe(2);
}, 20_000);

for (const state of ["pausing", "paused"] as const)
  test(`a machine that stays ${state} is an error, never a success`, async () => {
    const s = server([state]);
    const e = await failure(s, 1000);
    expect(e).toBeInstanceOf(OpError);
    expect(e).toMatchObject({ code: "machine.start_pending", exit: EXIT.timeout, details: { state } });
    expect(e!.message).toBe(`machine m_1 isn't running after 1 s (last state: ${state}). Run the same command again.`);
    expect(s.resumes()).toBe(1);
  });

for (const state of ["error", "deleted"] as const)
  test(`a machine that reads ${state} ends the wait at once`, async () => {
    const s = server(["pausing", state]);
    const e = await failure(s);
    expect(e).toMatchObject({ code: "machine.not_resumable", exit: EXIT.failed, details: { state } });
    expect(e!.message).toContain(`state: ${state}`);
    expect(s.reads()).toBe(2);
  });
