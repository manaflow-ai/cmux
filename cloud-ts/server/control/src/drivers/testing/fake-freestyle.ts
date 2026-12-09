// A fake of the provider's HTTP API for tests: the same routes, statuses and state rules the
// driver relies on, with each "VM" a local machine-agent process started the way the image
// starts it (boot file, pid file, instance probe). So the driver's real code runs end to end,
// and the agent's late binding and clone check run too. No memory snapshots: a "clone" is a new
// process over a copy of the source's files, including the source's boot file.

import { cpSync, existsSync, lstatSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import type { ProviderVm, VmState } from "../freestyle-api.ts";

const MACHINE_MAIN = resolve(import.meta.dir, "../../../../../apps/machine/src/main.ts");
const hex = (n: number) => Array.from(crypto.getRandomValues(new Uint8Array(n)), (b) => b.toString(16).padStart(2, "0")).join("");

type Vm = ProviderVm & { dir: string; proc: ReturnType<typeof Bun.spawn> | null; metadata: Record<string, string> };
type Snapshot = { id: string; dir: string | null; resources: ProviderVm["resources"] };
export type FakeCall = { method: string; path: string; status: number };

export class FakeFreestyle {
  readonly apiKey = `fake-${hex(8)}`;
  /** The id of the "image": a snapshot with no files, as a bake leaves it (no identity). */
  readonly image = "sh-image";
  readonly vms = new Map<string, Vm>();
  readonly snapshots = new Map<string, Snapshot>();
  readonly calls: FakeCall[] = [];
  /** Operations to answer with a 502 once, after doing them (a lost answer). Keyed "METHOD path-suffix". */
  private lose: string[] = [];
  private fail: string[] = [];
  private snapshotSlugs = new Map<string, string>();
  private server: ReturnType<typeof Bun.serve>;

  constructor(private readonly root: string) {
    mkdirSync(root, { recursive: true });
    this.snapshots.set(this.image, { id: this.image, dir: null, resources: { cpu: 2, memory: 4096, storage: 16384 } });
    this.server = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: (req) => this.handle(req) });
  }

  get baseUrl() {
    return `http://127.0.0.1:${this.server.port}`;
  }

  /** The next call whose "METHOD /path" ends with `suffix` is answered 503 without being applied. */
  failOnce(suffix: string) {
    this.fail.push(suffix);
  }

  /** The next call whose "METHOD /path" ends with `suffix` is applied, then answered 502. */
  loseAnswerOf(suffix: string) {
    this.lose.push(suffix);
  }

  stop() {
    for (const vm of this.vms.values()) this.kill(vm);
    this.server.stop(true);
    rmSync(this.root, { recursive: true, force: true });
  }

  private kill(vm: Vm) {
    if (!vm.proc) return;
    vm.proc.kill("SIGCONT");
    vm.proc.kill("SIGKILL");
    vm.proc = null;
  }

  /** Guest paths live under the VM's own folder. */
  private local(vm: Vm, guestPath: string) {
    return join(vm.dir, "rootfs", guestPath);
  }

  private boot(vm: Vm) {
    for (const d of ["home", "rootfs/var/lib/cloud-ts", "rootfs/run/cloud-ts"]) mkdirSync(join(vm.dir, d), { recursive: true });
    writeFileSync(join(vm.dir, "instance-id"), vm.id);
    vm.proc = Bun.spawn(["bun", MACHINE_MAIN], {
      env: {
        ...process.env,
        BUN_OPTIONS: "",
        CLOUD_TS_HOME: join(vm.dir, "home"),
        CLOUD_TS_BOOT_FILE: this.local(vm, "/var/lib/cloud-ts/boot.json"),
        CLOUD_TS_PID_FILE: this.local(vm, "/run/cloud-ts/machine.pid"),
        CLOUD_TS_INSTANCE_PROBE: `cat ${join(vm.dir, "instance-id")}`,
        CLOUD_TS_WARM: "",
      },
      stdout: "inherit",
      stderr: "inherit",
    });
    vm.state = "running";
  }

  /** Any call that touches the guest wakes a paused VM, as the provider does. */
  private wake(vm: Vm) {
    if (vm.state === "paused") {
      vm.proc?.kill("SIGCONT");
      vm.state = "running";
    } else if (vm.state === "stopped") this.boot(vm);
  }

  private find(idOrSlug: string): Vm | undefined {
    return this.vms.get(idOrSlug) ?? [...this.vms.values()].find((v) => v.slug === idOrSlug);
  }

  private view(vm: Vm): ProviderVm {
    return { id: vm.id, slug: vm.slug, state: vm.state, resources: { ...vm.resources }, snapshotId: vm.snapshotId, metadata: { ...vm.metadata } };
  }

  private async handle(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const key = `${req.method} ${url.pathname}`;
    let res: Response;
    if (req.headers.get("authorization") !== `Bearer ${this.apiKey}`) res = err(401, "UNAUTHORIZED", "bad key");
    else if (this.fail.some((s) => key.endsWith(s))) {
      this.fail.splice(this.fail.findIndex((s) => key.endsWith(s)), 1);
      res = err(503, "INTERNAL_ERROR", "Internal server error");
    } else {
      try {
        res = await this.route(req, url);
      } catch (e) {
        res = err(500, "INTERNAL_ERROR", (e as Error).message);
      }
    }
    const i = this.lose.findIndex((s) => key.endsWith(s));
    if (i >= 0 && res.ok) {
      this.lose.splice(i, 1);
      res = err(502, "BAD_GATEWAY", "answer lost");
    }
    this.calls.push({ method: req.method, path: url.pathname, status: res.status });
    return res;
  }

  private async route(req: Request, url: URL): Promise<Response> {
    const parts = url.pathname.split("/").filter(Boolean); // v5, vms, id, action…
    if (parts[0] !== "v5") return err(404, "NOT_FOUND", "no such route");
    if (parts[1] === "snapshots") {
      if (req.method === "GET" && !parts[2]) return Response.json({ totalCount: this.snapshots.size, snapshots: [...this.snapshots.values()].map((s) => ({ id: s.id })) });
      if (req.method === "GET" && parts[2]) {
        const key = decodeURIComponent(parts[2]);
        const s = this.snapshots.get(this.snapshotSlugs.get(key) ?? key);
        return s ? Response.json({ id: s.id }) : err(404, "NOT_FOUND", "no such snapshot");
      }
      if (req.method === "DELETE" && parts[2]) {
        const s = this.snapshots.get(decodeURIComponent(parts[2]));
        if (!s) return err(404, "NOT_FOUND", "no such snapshot");
        if (s.dir) rmSync(s.dir, { recursive: true, force: true });
        this.snapshots.delete(s.id);
        return new Response(null, { status: 204 });
      }
      return err(404, "NOT_FOUND", "no such route");
    }
    if (parts[1] !== "vms") return err(404, "NOT_FOUND", "no such route");

    if (!parts[2]) {
      if (req.method === "GET") {
        const q = url.searchParams.get("search") ?? "";
        const vms = [...this.vms.values()].filter((v) => !q || (v.slug ?? "").includes(q)).map((v) => this.view(v));
        return Response.json({ totalCount: vms.length, vms });
      }
      if (req.method === "POST") {
        const b = (await req.json()) as { slug?: string; snapshotId?: string; metadata?: Record<string, string>; firewall?: unknown };
        if (!b.firewall) return err(400, "INVALID_REQUEST", "firewall is required");
        if (b.slug && this.find(b.slug)) return err(409, "CONFLICT", "slug is taken");
        const snap = this.snapshots.get(b.snapshotId ?? this.image);
        if (!snap) return err(404, "NOT_FOUND", "no such snapshot");
        const id = `vm-${hex(16)}`;
        const vm: Vm = {
          id,
          slug: b.slug ?? null,
          state: "starting",
          resources: { ...snap.resources },
          snapshotId: snap.id,
          metadata: b.metadata ?? {},
          dir: join(this.root, id),
          proc: null,
        };
        if (snap.dir) cpSync(snap.dir, vm.dir, { recursive: true });
        this.vms.set(id, vm);
        this.boot(vm);
        return Response.json(this.view(vm), { status: 201 });
      }
      return err(404, "NOT_FOUND", "no such route");
    }

    const vm = this.find(decodeURIComponent(parts[2]));
    if (!vm) return err(404, "NOT_FOUND", "no such VM");
    const action = parts.slice(3).join("/");
    if (!action) {
      if (req.method === "GET") return Response.json(this.view(vm));
      if (req.method === "DELETE") {
        this.kill(vm);
        rmSync(vm.dir, { recursive: true, force: true });
        this.vms.delete(vm.id);
        return new Response(null, { status: 204 });
      }
    }
    if (req.method === "POST" && action === "pause") {
      if (vm.state !== "running") return err(409, "CONFLICT", `VM is ${vm.state}`);
      vm.proc?.kill("SIGSTOP");
      vm.state = "paused";
      return Response.json(this.view(vm));
    }
    if (req.method === "POST" && action === "start") {
      this.wake(vm);
      return Response.json(this.view(vm));
    }
    if (req.method === "POST" && action === "snapshot") {
      if (vm.state !== "running" && vm.state !== "paused") return err(409, "CONFLICT", `VM is ${vm.state}`);
      const b = (await req.json().catch(() => ({}))) as { slug?: string };
      if (b.slug && this.snapshotSlugs.has(b.slug)) return err(409, "CONFLICT", "slug is taken");
      const id = `sh-${hex(16)}`;
      const dir = join(this.root, "_snapshots", id);
      // A disk snapshot holds files only: the machine's extensions keep live sockets in its
      // home (host calls, the GitHub credential helper), which cpSync cannot copy.
      const plain = (src: string) => {
        const st = lstatSync(src, { throwIfNoEntry: false });
        return !st || !(st.isSocket() || st.isFIFO());
      };
      cpSync(vm.dir, dir, { recursive: true, filter: plain });
      // Only a snapshot that exists holds its slug.
      if (b.slug) this.snapshotSlugs.set(b.slug, id);
      rmSync(join(dir, "rootfs/run"), { recursive: true, force: true });
      this.snapshots.set(id, { id, dir, resources: { ...vm.resources } });
      return Response.json({ snapshotId: id, sourceVmId: vm.id, snapshot: { id } });
    }
    if (req.method === "POST" && action === "resize") {
      const b = (await req.json()) as Partial<ProviderVm["resources"]>;
      for (const k of ["cpu", "memory", "storage"] as const)
        if (b[k] != null && b[k] < vm.resources[k]) return err(400, "INVALID_REQUEST", `${k} can only grow`);
      Object.assign(vm.resources, Object.fromEntries(Object.entries(b).filter(([, v]) => v != null)));
      return Response.json(this.view(vm));
    }
    if (req.method === "POST" && action === "exec-await") {
      const b = (await req.json()) as { command: string; stdin?: string; timeoutMs?: number };
      this.wake(vm);
      const command = b.command.replaceAll("/run/cloud-ts", this.local(vm, "/run/cloud-ts")).replaceAll("/var/lib/cloud-ts", this.local(vm, "/var/lib/cloud-ts"));
      const p = Bun.spawn(["sh", "-c", command], {
        cwd: join(vm.dir, "home"),
        env: { ...process.env, HOME: join(vm.dir, "home") },
        stdin: b.stdin ? Buffer.from(b.stdin, "base64") : "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });
      const timer = setTimeout(() => p.kill(), b.timeoutMs ?? 30_000);
      const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
      clearTimeout(timer);
      return Response.json({ statusCode: p.signalCode ? null : code, stdout, stderr });
    }
    if (req.method === "PUT" && action === "fs/write") {
      const path = url.searchParams.get("path");
      if (!path?.startsWith("/")) return err(400, "INVALID_REQUEST", "path must be absolute");
      this.wake(vm);
      const to = this.local(vm, path);
      mkdirSync(dirname(to), { recursive: true });
      writeFileSync(`${to}.part`, new Uint8Array(await req.arrayBuffer()));
      renameSync(`${to}.part`, to);
      return new Response(null, { status: 204 });
    }
    return err(404, "NOT_FOUND", "no such route");
  }

  /** What a guest file holds, for assertions. */
  guestFile(vmId: string, path: string): string | null {
    const vm = this.vms.get(vmId);
    const f = vm && this.local(vm, path);
    return f && existsSync(f) ? readFileSync(f, "utf8") : null;
  }

  /** The VM's state as the provider would report it. */
  state(vmId: string): VmState | undefined {
    return this.vms.get(vmId)?.state;
  }
}

function err(status: number, code: string, message: string) {
  return Response.json({ code, message }, { status });
}
