import type {
  CreateThreadRequest,
  Ext,
  FromControl,
  MachineInfo,
  Principal,
  StoredEvent,
  ThreadInfo,
  ToMachine,
} from "@cloud-ts/protocol";
import type { Control } from "../control.ts";
import type { MachineDriver } from "../drivers/types.ts";
import type { RuntimeName, Timers } from "../runtime.ts";
import type { SqlDb } from "../sql.ts";

// The control plane's extension seam. Each parity workstream is one Feature in its own file
// under features/, listed once in features/index.ts. A feature never edits control.ts,
// server.ts or another feature; it uses only this interface.

export type RouteRequest = Request & { params: Record<string, string> };
export type RequestCtx = { principal: Principal | null; url: URL };
export type RouteHandler = (req: RouteRequest, rc: RequestCtx) => Response | Promise<Response>;
/** Key: "METHOD /path/:param". Plain handlers need a principal (401 without one). */
export type Routes = Record<string, RouteHandler | { public: true; handler: RouteHandler }>;

/** A live client socket, with the principal it authenticated as. */
export type LiveClient = { send(m: FromControl): void; principal: Principal | null };

export interface FeatureCtx {
  readonly control: Control;
  readonly sql: SqlDb;
  readonly driver: MachineDriver;
  readonly env: Record<string, string | undefined>;
  /** Send to a machine's agent; false when its link is down. */
  sendToMachine(machineId: string, m: ToMachine): boolean;
  /** Ext request to a machine, answered by an Ext with the same id and type `${type}.result`. */
  requestMachine<T = unknown>(machineId: string, ns: string, type: string, body?: unknown, timeoutMs?: number): Promise<T>;
  /** To every live client subscribed to everything ("*"). */
  broadcast(m: FromControl): void;
  /**
   * Periodic sweeps (TTL, pool upkeep, billing ticks). Use this instead of setInterval: on the
   * edge runtime it is the only timer that survives the control plane sleeping, and with
   * `when` it lets an idle team sleep (see ../runtime.ts).
   */
  readonly timers: Timers;
  /** Keep the control plane in memory until `p` settles (work that outlives its request). */
  waitUntil(p: Promise<unknown>): void;
}

export interface Feature {
  readonly name: string;
  /** Runtimes this feature can run on. Absent: all. `["bun"]` for one that needs child processes, the file system or bun:* modules. */
  readonly runtimes?: readonly RuntimeName[];
  init?(ctx: FeatureCtx): void | Promise<void>;
  routes?(ctx: FeatureCtx): Routes;
  /** First non-null principal wins; the built-in token auth runs last. */
  authenticate?(req: Request, ctx: FeatureCtx): Principal | null | Promise<Principal | null>;
  /** Extra env for a machine at boot (e.g. model route URL and token). */
  machineEnv?(machine: MachineInfo, ctx: FeatureCtx): Record<string, string> | Promise<Record<string, string>>;
  /**
   * Pick or make the machine for a new thread before the built-in pool/cold placement
   * (e.g. boot from an environment's snapshot). Return null to fall through.
   */
  placeThread?(req: CreateThreadRequest, principal: Principal | null, ctx: FeatureCtx): Promise<{ machineId: string } | null>;
  /** Runs after the machine is linked, before session.start (e.g. clone the repo). */
  beforeSessionStart?(
    a: { thread: ThreadInfo; machine: MachineInfo; req: CreateThreadRequest },
    ctx: FeatureCtx,
  ): Promise<{ cwd?: string; env?: Record<string, string> } | void>;
  onThreadCreated?(thread: ThreadInfo, principal: Principal | null, ctx: FeatureCtx): void;
  onThreadEvent?(thread: ThreadInfo, e: StoredEvent, ctx: FeatureCtx): void;
  onMachineExt?(machineId: string, msg: Ext, ctx: FeatureCtx): void;
  onClientExt?(client: LiveClient, msg: Ext, ctx: FeatureCtx): void;
  shutdown?(): void;
}
