import type { MachineSize } from "@cloud-ts/protocol";
import type { DriverCapabilities, MachineBoot, MachineDriver, MachineOwner } from "./types.ts";

// A driver over HTTP, for a control plane that cannot run a provider's SDK itself (an edge
// runtime has no child processes and no file system). `RemoteDriver` is the control-plane
// side and needs only `fetch`; `driverHandler` is the other side and wraps any MachineDriver
// in a `(Request) => Response` for whatever server hosts it (Bun.serve in development).
//
// Wire: POST <base>/<method> with the arguments as a JSON array; the answer is the result as
// JSON, or `{ "error": message }` with status 500.

const METHODS = ["create", "pause", "resume", "snapshot", "deleteSnapshot", "resize", "exec", "destroy"] as const;
type Method = (typeof METHODS)[number];

export type RemoteDriverOpts = {
  url: string; // e.g. http://127.0.0.1:4790/driver
  token?: string; // sent as a bearer
  name?: string;
  capabilities?: Partial<DriverCapabilities>;
  fetch?: typeof fetch;
};

export class RemoteDriver implements MachineDriver {
  readonly name: string;
  readonly capabilities: DriverCapabilities;
  constructor(private readonly o: RemoteDriverOpts) {
    this.name = o.name ?? "remote";
    this.capabilities = { pause: true, snapshot: true, resize: false, exec: false, ...o.capabilities };
  }

  private async call<T>(method: Method, ...args: unknown[]): Promise<T> {
    const r = await (this.o.fetch ?? fetch)(`${this.o.url.replace(/\/$/, "")}/${method}`, {
      method: "POST",
      headers: { "content-type": "application/json", ...(this.o.token ? { authorization: `Bearer ${this.o.token}` } : {}) },
      body: JSON.stringify(args),
    });
    const j = (await r.json().catch(() => ({}))) as { error?: string; result?: T };
    if (!r.ok) throw new Error(j.error ?? `driver ${method}: HTTP ${r.status}`);
    return j.result as T;
  }

  // The machine's owner goes along as the last argument: the other side may need it and keeps no memory of its own.
  create(opts: { size: MachineSize; boot: MachineBoot; snapshot?: string; owner?: MachineOwner }) {
    return this.call<{ providerId: string }>("create", opts);
  }
  pause(providerId: string, owner?: MachineOwner) {
    return this.call<void>("pause", providerId, owner);
  }
  resume(providerId: string, boot: MachineBoot, owner?: MachineOwner) {
    return this.call<void>("resume", providerId, boot, owner);
  }
  snapshot(providerId: string, owner?: MachineOwner) {
    return this.call<{ snapshotId: string }>("snapshot", providerId, owner);
  }
  deleteSnapshot(snapshotId: string) {
    return this.call<void>("deleteSnapshot", snapshotId);
  }
  resize(providerId: string, size: MachineSize, owner?: MachineOwner) {
    return this.call<void>("resize", providerId, size, owner);
  }
  exec(providerId: string, cmd: string[], owner?: MachineOwner) {
    return this.call<{ code: number | null; stdout: string; stderr: string }>("exec", providerId, cmd, owner);
  }
  destroy(providerId: string, owner?: MachineOwner) {
    return this.call<void>("destroy", providerId, owner);
  }
}

/** Serve `driver` to a RemoteDriver. Returns null for a path that is not under `prefix`. */
export function driverHandler(driver: MachineDriver, o: { prefix?: string; token?: string } = {}) {
  const prefix = (o.prefix ?? "/driver").replace(/\/$/, "");
  return async (req: Request): Promise<Response | null> => {
    const path = new URL(req.url).pathname;
    if (!path.startsWith(`${prefix}/`)) return null;
    if (o.token && req.headers.get("authorization") !== `Bearer ${o.token}`) return Response.json({ error: "forbidden" }, { status: 403 });
    const method = path.slice(prefix.length + 1) as Method;
    const fn = METHODS.includes(method) ? (driver[method] as ((...a: unknown[]) => Promise<unknown>) | undefined) : undefined;
    if (req.method !== "POST" || !fn) return Response.json({ error: `no driver method ${method}` }, { status: 404 });
    try {
      const args = (await req.json()) as unknown[];
      return Response.json({ result: (await fn.apply(driver, args)) ?? null });
    } catch (e) {
      return Response.json({ error: (e as Error).message }, { status: 500 });
    }
  };
}

/** A driver for a control plane with no provider configured: every start fails with a clear message. */
export class NoDriver implements MachineDriver {
  readonly name = "none";
  readonly capabilities = { pause: false, snapshot: false, resize: false, exec: false };
  private no(): never {
    throw new Error("no machine driver is configured for this control plane");
  }
  async create(): Promise<{ providerId: string }> {
    return this.no();
  }
  async pause() {}
  async resume() {
    this.no();
  }
  async snapshot(): Promise<{ snapshotId: string }> {
    return this.no();
  }
  async destroy() {}
}
