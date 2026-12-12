// A thin client for the Freestyle VM API (https://api.freestyle.sh, /v5). Only the calls the
// driver and the image build need. No retries here: the driver decides what is safe to repeat.

export type VmState = "starting" | "running" | "pausing" | "paused" | "stopped";

export type ProviderVm = {
  id: string; // "vm-<uuid>"
  slug?: string | null;
  state: VmState;
  resources: { cpu: number; memory: number; storage: number }; // vCPU, MiB, MiB
  snapshotId?: string | null;
  metadata?: Record<string, string>;
};

export type CreateVmBody = {
  slug?: string;
  displayName?: string;
  snapshotId?: string;
  metadata?: Record<string, string>;
  /** Delete the VM this long after create, whatever it is doing (a deadline for test machines). */
  ttlSeconds?: number;
  idleTimeoutSeconds?: number;
  autoDeleteSeconds?: number;
  firewall: { rules: unknown[] };
  /** The private network to put the VM on (at most one). */
  networks?: { vpc: string }[];
};

export type ProviderVpc = { id: string; slug?: string | null; cidr: string };

/** A WireGuard tunnel into private networks: this computer dials it, the networks' VMs reach this computer through it. */
export type ProviderTunnel = {
  id: string;
  slug?: string | null;
  /** A wg-quick config; its PrivateKey is filled only in the answer of a create or a key rotation. */
  clientConfig: string;
  clientPrivateKey?: string;
  /** Per attached network: the address its VMs see this computer at. */
  attachments: { vpcId: string; ipv4?: string | null }[];
};

export type ExecResult = { statusCode?: number | null; stdout?: string | null; stderr?: string | null };

export class ProviderError extends Error {
  constructor(
    readonly operation: string,
    /** HTTP status, or null when no response arrived (timeout, connection lost). */
    readonly status: number | null,
    readonly code: string | null,
    detail: string,
  ) {
    super(`${operation}: ${status ?? "no response"}${code ? ` ${code}` : ""}${detail ? ` ${detail}` : ""}`);
  }
  /** True when the provider may have applied the call anyway (no answer, or a server fault). */
  get indeterminate() {
    return this.status === null || this.status === 408 || this.status >= 500;
  }
}

export type ApiOptions = {
  apiKey: string;
  baseUrl?: string;
  fetch?: (req: Request) => Promise<Response>;
  timeoutMs?: number;
  /** Called after every call: for timing tables and tests. */
  onCall?: (c: { operation: string; method: string; path: string; status: number | null; ms: number }) => void;
};

/** The rule that lets a VM reach the public internet (the firewall allows nothing by default). */
export const PUBLIC_EGRESS = { action: "allow", source: {}, destination: { public: true } };

export class FreestyleApi {
  private readonly base: string;
  private readonly send: (req: Request) => Promise<Response>;
  constructor(private readonly o: ApiOptions) {
    this.base = (o.baseUrl ?? "https://api.freestyle.sh").replace(/\/+$/, "");
    this.send = o.fetch ?? ((r) => fetch(r));
  }

  private async call(
    operation: string,
    method: string,
    path: string,
    init: { json?: unknown; raw?: Uint8Array | Blob; timeoutMs?: number; okStatuses?: number[] } = {},
  ): Promise<{ status: number; body: unknown }> {
    const headers: Record<string, string> = { authorization: `Bearer ${this.o.apiKey}`, accept: "application/json" };
    let body: BodyInit | undefined;
    if (init.json !== undefined) {
      headers["content-type"] = "application/json";
      body = JSON.stringify(init.json);
    } else if (init.raw !== undefined) {
      headers["content-type"] = "application/octet-stream";
      body = init.raw as BodyInit;
    }
    const t = performance.now();
    let status: number | null = null;
    try {
      const res = await this.send(
        new Request(this.base + path, { method, headers, body, signal: AbortSignal.timeout(init.timeoutMs ?? this.o.timeoutMs ?? 30_000) }),
      );
      status = res.status;
      const text = await res.text();
      let parsed: unknown = null;
      if (text) {
        try {
          parsed = JSON.parse(text);
        } catch {
          parsed = text;
        }
      }
      if (!res.ok && !init.okStatuses?.includes(res.status)) {
        const e = (parsed && typeof parsed === "object" ? parsed : {}) as { code?: string; message?: string };
        throw new ProviderError(operation, res.status, e.code ?? null, e.message ?? (typeof parsed === "string" ? parsed.slice(0, 200) : ""));
      }
      return { status: res.status, body: parsed };
    } catch (e) {
      if (e instanceof ProviderError) throw e;
      throw new ProviderError(operation, null, null, (e as Error).message);
    } finally {
      this.o.onCall?.({ operation, method, path, status, ms: performance.now() - t });
    }
  }

  private vm(idOrSlug: string, tail = "") {
    return `/v5/vms/${encodeURIComponent(idOrSlug)}${tail}`;
  }

  async createVm(body: CreateVmBody): Promise<ProviderVm> {
    return (await this.call("createVm", "POST", "/v5/vms", { json: body, timeoutMs: 120_000 })).body as ProviderVm;
  }

  /** The VM by id or slug, or null when there is none. */
  async getVm(idOrSlug: string): Promise<ProviderVm | null> {
    const r = await this.call("getVm", "GET", this.vm(idOrSlug), { okStatuses: [404] });
    return r.status === 404 ? null : (r.body as ProviderVm);
  }

  async listVms(q: { search?: string; limit?: number; offset?: number } = {}): Promise<{ totalCount: number; vms: ProviderVm[] }> {
    const p = new URLSearchParams();
    if (q.search) p.set("search", q.search);
    p.set("limit", String(q.limit ?? 100));
    if (q.offset) p.set("offset", String(q.offset));
    return (await this.call("listVms", "GET", `/v5/vms?${p}`)).body as { totalCount: number; vms: ProviderVm[] };
  }

  /** False when the VM was already gone. */
  async deleteVm(id: string): Promise<boolean> {
    return (await this.call("deleteVm", "DELETE", this.vm(id), { okStatuses: [404], timeoutMs: 60_000 })).status !== 404;
  }

  async pauseVm(id: string): Promise<ProviderVm> {
    return (await this.call("pauseVm", "POST", this.vm(id, "/pause"), { timeoutMs: 120_000 })).body as ProviderVm;
  }

  /** Resume a paused VM (memory kept) or boot a stopped one. */
  async startVm(id: string): Promise<ProviderVm> {
    return (await this.call("startVm", "POST", this.vm(id, "/start"), { timeoutMs: 120_000 })).body as ProviderVm;
  }

  async snapshotVm(id: string, body: { slug?: string; displayName?: string; ttlSeconds?: number } = {}): Promise<{ snapshotId: string }> {
    return (await this.call("snapshotVm", "POST", this.vm(id, "/snapshot"), { json: body, timeoutMs: 300_000 })).body as { snapshotId: string };
  }

  /** The snapshot by id or slug, or null when there is none. */
  async getSnapshot(idOrSlug: string): Promise<{ id: string; slug?: string | null } | null> {
    const r = await this.call("getSnapshot", "GET", `/v5/snapshots/${encodeURIComponent(idOrSlug)}`, { okStatuses: [404] });
    return r.status === 404 ? null : (r.body as { id: string; slug?: string | null });
  }

  /** False when the snapshot was already gone. */
  async deleteSnapshot(id: string): Promise<boolean> {
    const r = await this.call("deleteSnapshot", "DELETE", `/v5/snapshots/${encodeURIComponent(id)}`, { okStatuses: [404], timeoutMs: 60_000 });
    return r.status !== 404;
  }

  async listSnapshots(q: { search?: string; limit?: number } = {}): Promise<{ totalCount: number; snapshots: { id: string; slug?: string | null }[] }> {
    const p = new URLSearchParams();
    if (q.search) p.set("search", q.search);
    p.set("limit", String(q.limit ?? 100));
    return (await this.call("listSnapshots", "GET", `/v5/snapshots?${p}`)).body as {
      totalCount: number;
      snapshots: { id: string; slug?: string | null }[];
    };
  }

  /** Grow-only on every axis; omitted axes keep their value. Memory and storage in MiB. */
  async resizeVm(id: string, to: { cpu?: number; memory?: number; storage?: number }): Promise<ProviderVm> {
    return (await this.call("resizeVm", "POST", this.vm(id, "/resize"), { json: to, timeoutMs: 120_000 })).body as ProviderVm;
  }

  async exec(id: string, o: { command: string; timeoutMs?: number; linuxUser?: string; stdin?: string; env?: Record<string, string> }): Promise<ExecResult> {
    const timeoutMs = o.timeoutMs ?? 30_000;
    const json = { command: o.command, timeoutMs, linuxUser: o.linuxUser, stdin: o.stdin ? Buffer.from(o.stdin).toString("base64") : undefined, env: o.env };
    return (await this.call("execVm", "POST", this.vm(id, "/exec-await"), { json, timeoutMs: timeoutMs + 10_000 })).body as ExecResult;
  }

  async createVpc(body: { slug: string; displayName?: string; cidr?: string }): Promise<ProviderVpc> {
    return (await this.call("createVpc", "POST", "/v5/vpcs", { json: body })).body as ProviderVpc;
  }

  async getVpc(idOrSlug: string): Promise<ProviderVpc | null> {
    const r = await this.call("getVpc", "GET", `/v5/vpcs/${encodeURIComponent(idOrSlug)}`, { okStatuses: [404] });
    return r.status === 404 ? null : (r.body as ProviderVpc);
  }

  async deleteVpc(idOrSlug: string): Promise<boolean> {
    return (await this.call("deleteVpc", "DELETE", `/v5/vpcs/${encodeURIComponent(idOrSlug)}`, { okStatuses: [404] })).status !== 404;
  }

  async createTunnel(body: { slug: string; displayName?: string; vpcs: { vpc: string }[] }): Promise<ProviderTunnel> {
    return (await this.call("createTunnel", "POST", "/v5/tunnels", { json: body })).body as ProviderTunnel;
  }

  async getTunnel(idOrSlug: string): Promise<ProviderTunnel | null> {
    const r = await this.call("getTunnel", "GET", `/v5/tunnels/${encodeURIComponent(idOrSlug)}`, { okStatuses: [404] });
    return r.status === 404 ? null : (r.body as ProviderTunnel);
  }

  /** New keys for a tunnel (the old ones stop working); the answer holds the only copy of the private key. */
  async rotateTunnelKey(idOrSlug: string): Promise<ProviderTunnel> {
    return (await this.call("rotateTunnelKey", "POST", `/v5/tunnels/${encodeURIComponent(idOrSlug)}/rotate-key`, { json: {} })).body as ProviderTunnel;
  }

  async deleteTunnel(idOrSlug: string): Promise<boolean> {
    return (await this.call("deleteTunnel", "DELETE", `/v5/tunnels/${encodeURIComponent(idOrSlug)}`, { okStatuses: [404] })).status !== 404;
  }

  /** Atomic write of a file inside the guest (owned by root). */
  async writeFile(id: string, path: string, content: string | Uint8Array | Blob, mode = 0o644): Promise<void> {
    const raw = typeof content === "string" ? new TextEncoder().encode(content) : content;
    const q = new URLSearchParams({ path, mode: String(mode) });
    await this.call("writeFile", "PUT", this.vm(id, `/fs/write?${q}`), { raw, timeoutMs: 600_000 });
  }
}
