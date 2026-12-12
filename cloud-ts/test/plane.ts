import { afterAll as bunAfterAll, beforeAll as bunBeforeAll, test as bunTest } from "bun:test";
import { existsSync } from "node:fs";
import { resolve } from "node:path";
import type { MachineInfo, StoredEvent, ThreadInfo } from "@cloud-ts/protocol";

// The one seam between the client's tests and a control plane. The client (apps/cmux-bridge,
// packages/client) is tested against a real plane started in this process, and the plane's code
// is not the client's: it lives in cloud-ts/server while that folder is here, and in the private
// platform repo once it moves. A test that needs a plane imports `start`, `test`, `beforeAll` and
// `afterAll` from this file instead of the server and bun:test.
//
// CLOUD_TS_PLANE names the plane's entry (a `main.ts` that exports `start`), in any checkout;
// with none, the one in this tree is used when it is here. No plane: every test of the file is
// skipped and says so, and nothing imports the server.

const IN_TREE = resolve(import.meta.dir, "../server/control/src/main.ts");
const entry = process.env.CLOUD_TS_PLANE ? resolve(process.env.CLOUD_TS_PLANE) : existsSync(IN_TREE) ? IN_TREE : undefined;
// A plane that was named and is not there is a mistake, not "no plane": the tests fail.
if (process.env.CLOUD_TS_PLANE && !existsSync(entry!)) throw new Error(`CLOUD_TS_PLANE ${entry} does not exist`);

/** Whether there is a control plane to test against. */
export const hasPlane = entry !== undefined;

/**
 * A started control plane: the part of what the plane's `start` returns that the client's tests
 * read. Written out here, in the protocol's types, so the client's tests compile without the
 * server's sources; the plane's own tests use its full type.
 */
export interface Plane {
  /** Where it listens, `http://127.0.0.1:<port>`. */
  url: string;
  stop(): Promise<void> | void;
  control: {
    getMachine(id: string): MachineInfo | undefined;
    getThread(id: string): ThreadInfo | undefined;
    listThreads(): ThreadInfo[];
    pauseMachine(id: string): Promise<unknown>;
    deleteMachine(id: string): Promise<unknown>;
    machineToken(machineId: string): string | undefined;
    events(threadId: string, since?: number): StoredEvent[];
    exec(machineId: string, cmd: string[], cwd?: string): Promise<{ code: number | null; stdout: string; stderr: string }>;
  };
  store: { events(threadId: string, since?: number): StoredEvent[] };
  sql: { get<T>(sql: string, ...params: (string | number | null)[]): T | undefined };
}

const loaded = entry ? ((await import(entry)) as { start: (o?: Record<string, unknown>) => Promise<Plane> }) : undefined;

/** Starts the control plane (the plane's own `start`). Only call it inside `beforeAll` or a `test` of this file. */
export const start = (o?: Record<string, unknown>): Promise<Plane> => {
  if (!loaded) throw new Error("no control plane: set CLOUD_TS_PLANE to its main.ts");
  return loaded.start(o);
};

// With no plane every form of `test` skips (`test.skipIf(...)`, `test.only`, ... included).
const skipped = Object.assign((...a: Parameters<typeof bunTest>) => bunTest.skip(...a), {
  skip: bunTest.skip,
  only: bunTest.skip,
  todo: bunTest.todo,
  skipIf: () => bunTest.skip,
  if: () => bunTest.skip,
});

/** `test`, skipped when there is no plane. */
export const test = (hasPlane ? bunTest : skipped) as typeof bunTest;
/** `beforeAll` and `afterAll`, not run when there is no plane. */
export const beforeAll = (hasPlane ? bunBeforeAll : () => {}) as typeof bunBeforeAll;
export const afterAll = (hasPlane ? bunAfterAll : () => {}) as typeof bunAfterAll;
