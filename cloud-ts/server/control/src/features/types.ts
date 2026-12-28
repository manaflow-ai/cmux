import type {
  CreateThreadRequest,
  Ext,
  FromControl,
  MachineInfo,
  MachineSize,
  Principal,
  StoredEvent,
  ThreadInfo,
  ToMachine,
} from "@cloud-ts/protocol";
import type { Control, ResumeSample } from "../control.ts";
import type { MachineDriver } from "../drivers/types.ts";
import type { RuntimeName, Timers } from "../runtime.ts";
import type { SqlDb } from "../sql.ts";

// The control plane's extension seam. Each parity workstream is one Feature in its own file
// under features/, listed once in features/index.ts. A feature never edits control.ts,
// server.ts or another feature; it uses only this interface.

export type RouteRequest = Request & { params: Record<string, string> };
export type RequestCtx = {
  principal: Principal | null;
  url: URL;
  /** Set this request's idle timeout in seconds (0: none), for a long or streamed answer. Absent when the server has none. */
  setIdleTimeout?(seconds: number): void;
};
export type RouteHandler = (req: RouteRequest, rc: RequestCtx) => Response | Promise<Response>;
/** Key: "METHOD /path/:param". Plain handlers need a principal (401 without one). */
export type Routes = Record<string, RouteHandler | { public: true; handler: RouteHandler }>;

/** A live client socket, with the principal it authenticated as. */
export type LiveClient = {
  send(m: FromControl): void;
  principal: Principal | null;
  /** Binary frame to this client (see protocol/src/ext/bin.ts). Absent on a transport without binary frames. */
  sendBin?(ns: string, payload: Uint8Array): void;
  /**
   * A name for this socket that outlives the control plane's memory (edge: kept with the socket). Absent on a
   * long-lived process, where the object itself is the identity. State a feature must find again after a
   * memory drop is stored under it (streams.ts) and resolved with `FeatureCtx.clientById`.
   */
  readonly id?: string;
};

export interface FeatureCtx {
  readonly control: Control;
  readonly sql: SqlDb;
  readonly driver: MachineDriver;
  readonly env: Record<string, string | undefined>;
  /** Send to a machine's agent; false when its link is down. */
  sendToMachine(machineId: string, m: ToMachine): boolean;
  /** Binary frame to a machine's extension `ns` (no JSON, no base64); false when its link is down. */
  sendBinToMachine(machineId: string, ns: string, payload: Uint8Array): boolean;
  /** Ext request to a machine, answered by an Ext with the same id and type `${type}.result`. */
  requestMachine<T = unknown>(machineId: string, ns: string, type: string, body?: unknown, timeoutMs?: number): Promise<T>;
  /** To every live client subscribed to everything ("*"); with a team id, only to clients that may see that team. */
  broadcast(m: FromControl, teamId?: string | null): void;
  /**
   * Periodic sweeps (TTL, pool upkeep, billing ticks). Use this instead of setInterval: on the
   * edge runtime it is the only timer that survives the control plane sleeping, and with
   * `when` it lets an idle team sleep (see ../runtime.ts).
   */
  readonly timers: Timers;
  /** Keep the control plane in memory until `p` settles (work that outlives its request). */
  waitUntil(p: Promise<unknown>): void;
  /** The connected live client with this `LiveClient.id`. Absent where sockets have no such id. */
  clientById?(id: string): LiveClient | undefined;
  /**
   * Answer a request to this control plane's own HTTP API in process, as the caller the request's headers
   * name. Present where the control plane cannot reach itself over the network (edge: an object behind a
   * front that it must not call back through). Absent: fetch the public origin.
   */
  localFetch?(req: Request): Promise<Response>;
  /**
   * A suffix for a token or state this control plane hands out and later receives on a request that names no
   * team (a machine's HTTP call, a model route call, an OAuth callback). A stateless front reads it to find
   * this control plane again (edge: "~<team object>"). Empty on a single process. It is routing, never proof:
   * the value is still checked here.
   */
  routeTag(): string;
}

/** A machine about to join the running set: a create (no record yet) or a resume. */
export type MachineAdmission = {
  action: "create" | "resume";
  size: MachineSize;
  teamId: string | null;
  pooled: boolean;
  machine?: MachineInfo; // set on resume
};

export interface Feature {
  readonly name: string;
  /** Runtimes this feature can run on. Absent: all. `["bun"]` for one that needs child processes, the file system or bun:* modules. */
  readonly runtimes?: readonly RuntimeName[];
  init?(ctx: FeatureCtx): void | Promise<void>;
  routes?(ctx: FeatureCtx): Routes;
  /** First non-null principal wins; the built-in token auth runs last. */
  authenticate?(req: Request, ctx: FeatureCtx): Principal | null | Promise<Principal | null>;
  /**
   * Runs before a machine is created or resumed; throw to refuse it (caps). A hook that
   * returns nothing runs with no yield before the record changes, so two calls cannot both pass.
   */
  admitMachine?(a: MachineAdmission, ctx: FeatureCtx): void | Promise<void>;
  /** Synchronously reject incompatible credentials before a new or existing chat acquires an inference mode. */
  validateInferenceMode?(threadId: string, start: CreateThreadRequest | undefined, ctx: FeatureCtx): void;
  /** Extra env for a machine at boot (e.g. model route URL and token). */
  machineEnv?(machine: MachineInfo, ctx: FeatureCtx): Record<string, string> | Promise<Record<string, string>>;
  /**
   * Pick or make the machine for a new thread before the built-in pool/cold placement
   * (e.g. boot from an environment's snapshot). Return null to fall through.
   */
  placeThread?(req: CreateThreadRequest, principal: Principal | null, ctx: FeatureCtx): Promise<{ machineId: string } | null>;
  /**
   * Runs after the machine is linked, before session.start (e.g. clone the repo). `context` is
   * text put in front of the first prompt (e.g. team knowledge); the stored user event keeps
   * the person's own words.
   */
  beforeSessionStart?(
    a: { thread: ThreadInfo; machine: MachineInfo; req: CreateThreadRequest },
    ctx: FeatureCtx,
  ): Promise<{ cwd?: string; env?: Record<string, string>; context?: string } | void>;
  /**
   * The environment a session of this thread is given again when its machine lost it (the agent restarted): what
   * `beforeSessionStart` gave it and can be made again without the start's request. Called for each prompt,
   * so it must be cheap and make nothing new each time.
   */
  sessionEnv?(thread: ThreadInfo, ctx: FeatureCtx): Record<string, string> | undefined;
  onThreadCreated?(thread: ThreadInfo, principal: Principal | null, ctx: FeatureCtx): void;
  onThreadEvent?(thread: ThreadInfo, e: StoredEvent, ctx: FeatureCtx): void;
  /** A paused or sleeping machine was woken for someone's work and is ready for it (Control.resumeSamples). */
  onResume?(sample: ResumeSample, ctx: FeatureCtx): void;
  /** A provider mark reached a resume sample already written by `onResume` (its agent dialed in first). */
  onResumeMarked?(sample: ResumeSample, ctx: FeatureCtx): void;
  onMachineExt?(machineId: string, msg: Ext, ctx: FeatureCtx): void;
  onClientExt?(client: LiveClient, msg: Ext, ctx: FeatureCtx): void;
  /**
   * Client Ext messages that are a standing registration of the socket that sent them ("I serve these folders",
   * "I am a host"), which the feature keeps in memory. A runtime that drops memory while sockets stay
   * connected (edge) stores the socket's latest message of each `keep` type and hands it to `onClientExt` again
   * (without an id, so nothing is answered twice) after a wake-up. `drop` maps a type that ends a registration to
   * the kept type it ends. The handler must be idempotent.
   */
  readonly stickyExt?: { readonly ns: string; readonly keep: readonly string[]; readonly drop?: Readonly<Record<string, string>> };
  /** Binary frames, routed by namespace: only the feature whose `binNs` equals the frame's ns gets it. */
  readonly binNs?: string;
  onMachineBin?(machineId: string, payload: Uint8Array, ctx: FeatureCtx): void;
  onClientBin?(client: LiveClient, payload: Uint8Array, ctx: FeatureCtx): void;
  /** A live client socket closed. */
  onClientClose?(client: LiveClient, ctx: FeatureCtx): void;
  shutdown?(ctx: FeatureCtx): void;
}
