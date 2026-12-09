import { readFileSync } from "node:fs";
import type { MachineSize } from "@cloud-ts/protocol";
import { type ApiOptions, FreestyleApi, ProviderError, type ProviderVm, PUBLIC_EGRESS } from "./freestyle-api.ts";
import type { MachineBoot, MachineDriver, MachineOwner, ResumeHooks } from "./types.ts";

/** The size ladder the current Cloud offers on this provider (vCPU, memory, disk), sm to 2xl. */
export const PROVIDER_SIZES: Record<MachineSize, { cpu: number; memoryMiB: number; storageMiB: number }> = {
  sm: { cpu: 2, memoryMiB: 4 * 1024, storageMiB: 16 * 1024 },
  md: { cpu: 4, memoryMiB: 8 * 1024, storageMiB: 32 * 1024 },
  lg: { cpu: 8, memoryMiB: 16 * 1024, storageMiB: 64 * 1024 },
  xl: { cpu: 16, memoryMiB: 32 * 1024, storageMiB: 128 * 1024 },
  "2xl": { cpu: 32, memoryMiB: 64 * 1024, storageMiB: 128 * 1024 },
};

/** Where the image keeps the agent's files (server/image/ builds an image to this contract). */
export const GUEST = {
  user: "ubuntu",
  bootFile: "/var/lib/cloud-ts/boot.json",
  pidFile: "/run/cloud-ts/machine.pid",
};

export type FreestyleDriverOptions = {
  api: FreestyleApi | ApiOptions;
  /**
   * The snapshot new machines start from: the v2 image, taken with the agent running, its
   * harnesses warm and no identity. One id for every size (a larger machine is grown after
   * create), or an id per size (no resize on the start path).
   */
  image: string | Partial<Record<MachineSize, string>>;
  /** Slug prefix of every VM this driver makes. A slug is prefix + machine id, unique per account. */
  slugPrefix?: string;
  /** Delete each VM this many seconds after create (benches and tests; unset in production). */
  ttlSeconds?: number;
  /** Same deadline for snapshots taken through the driver. */
  snapshotTtlSeconds?: number;
  displayName?: string;
  /** Tell the agent to close its link before a pause, so the control plane never holds a dead one. Default true. */
  parkBeforePause?: boolean;
  /**
   * Put every VM on this private network, and let it reach the far side of this tunnel: the
   * control plane's computer, dialed by a WireGuard client there (server/e2e/private-link.ts).
   * The VMs then reach the plane at a private address, with no public relay in between.
   */
  network?: { vpc: string; tunnelId: string };
  /** Base delay between retries of a call the provider failed with a server fault (tests shorten it). */
  retryDelayMs?: number;
};

/** Reads the API key from FREESTYLE_API_KEY, or from the dotenv file FREESTYLE_ENV_FILE names. */
export function apiKeyFromEnv(env: Record<string, string | undefined> = process.env): string {
  if (env.FREESTYLE_API_KEY) return env.FREESTYLE_API_KEY;
  const file = env.FREESTYLE_ENV_FILE;
  if (file) {
    const m = /^(?:export\s+)?FREESTYLE_API_KEY=(.*)$/m.exec(readFileSync(file, "utf8"));
    if (m?.[1]) return m[1].trim().replace(/^["']|["']$/g, "");
  }
  throw new Error("no provider key: set FREESTYLE_API_KEY or FREESTYLE_ENV_FILE");
}

const shq = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;

/**
 * Machines as Freestyle VMs. A create resumes the image's memory snapshot, so the VM wakes
 * with the machine agent already running and its harnesses warm; the driver then writes the
 * boot file and the agent dials home. Pause keeps memory. Every call is safe to repeat:
 * a create is keyed by a slug made from the machine id, the others by the provider id.
 */
export class FreestyleDriver implements MachineDriver {
  readonly name = "freestyle";
  readonly capabilities = { pause: true, snapshot: true, resize: true, exec: true, linksFolders: true };
  readonly api: FreestyleApi;
  private readonly prefix: string;
  /** The boot file last written per VM, so a resume rewrites it only when it changed. */
  private written = new Map<string, string>();
  /** The VMs this process paused, whose next resume rewrites the boot file ("dial now"). */
  private pausedAt = new Map<string, number>();

  constructor(private readonly o: FreestyleDriverOptions) {
    this.api = o.api instanceof FreestyleApi ? o.api : new FreestyleApi(o.api);
    this.prefix = o.slugPrefix ?? "cts2-";
  }

  slug(machineId: string) {
    return `${this.prefix}${machineId.toLowerCase().replace(/[^a-z0-9]+/g, "-")}`.slice(0, 63).replace(/-+$/, "");
  }

  private imageFor(size: MachineSize): string {
    if (typeof this.o.image === "string") return this.o.image;
    const id = this.o.image[size] ?? this.o.image.sm ?? Object.values(this.o.image)[0];
    if (!id) throw new Error("no image snapshot configured");
    return id;
  }

  async create(opts: { size: MachineSize; boot: MachineBoot; snapshot?: string }): Promise<{ providerId: string }> {
    const slug = this.slug(opts.boot.machineId);
    const metadata = { cts_machine: opts.boot.machineId.slice(0, 63) };
    let vm: ProviderVm;
    try {
      vm = await this.api.createVm({
        slug,
        displayName: this.o.displayName ?? `cloud-ts ${opts.boot.machineId}`,
        metadata,
        snapshotId: opts.snapshot ?? this.imageFor(opts.size),
        ...(this.o.ttlSeconds ? { ttlSeconds: this.o.ttlSeconds } : {}),
        firewall: { rules: this.o.network ? [PUBLIC_EGRESS, { action: "allow", source: {}, destination: { tunnelId: this.o.network.tunnelId } }] : [PUBLIC_EGRESS] },
        ...(this.o.network ? { networks: [{ vpc: this.o.network.vpc }] } : {}),
      });
    } catch (e) {
      // A repeat of a create that already happened (409: the slug is taken), or a create whose
      // answer was lost: the slug names at most one VM, so adopt it when it is this machine's.
      if (!(e instanceof ProviderError) || !(e.status === 409 || e.indeterminate)) throw e;
      const found = await this.api.getVm(slug);
      if (!found || found.metadata?.cts_machine !== metadata.cts_machine) throw e;
      vm = found;
    }
    try {
      if (vm.state === "paused" || vm.state === "stopped") vm = await this.api.startVm(vm.id);
      await this.grow(vm, opts.size);
      await this.writeBoot(vm.id, opts.boot);
    } catch (e) {
      // The caller drops a machine whose create failed: delete its VM too, or it runs unowned.
      await this.destroy(vm.id).catch(() => {});
      throw e;
    }
    return { providerId: vm.id };
  }

  /** Grow the VM to `size` on the axes where it is smaller. No call when it is already there. */
  private async grow(vm: ProviderVm, size: MachineSize) {
    const want = PROVIDER_SIZES[size];
    const to: { cpu?: number; memory?: number; storage?: number } = {};
    if (vm.resources.cpu < want.cpu) to.cpu = want.cpu;
    if (vm.resources.memory < want.memoryMiB) to.memory = want.memoryMiB;
    if (vm.resources.storage < want.storageMiB) to.storage = want.storageMiB;
    if (Object.keys(to).length === 0) return;
    const reached = (r?: ProviderVm["resources"]) => !!r && r.cpu >= want.cpu && r.memory >= want.memoryMiB && r.storage >= want.storageMiB;
    // The provider applies a resize in the background: the call may fail with a server fault
    // while the resize goes on, and a repeat then answers 409 until it is done. So after any
    // such answer, wait for the VM to reach the size, asking again now and then.
    const step = this.o.retryDelayMs ?? 500;
    for (let i = 0; ; i++) {
      try {
        if (i % 4 === 0) await this.api.resizeVm(vm.id, to);
      } catch (e) {
        if (!(e instanceof ProviderError) || !(e.indeterminate || e.status === 409)) throw e;
        if (i >= 120) throw e;
      }
      if (reached((await this.api.getVm(vm.id))?.resources)) return;
      if (i >= 120) throw new Error(`resize of ${vm.id} did not finish`);
      await Bun.sleep(step);
    }
  }

  private bootJson(providerId: string, boot: MachineBoot) {
    return JSON.stringify({
      machineId: boot.machineId,
      token: boot.token,
      controlUrl: boot.controlUrl,
      warm: boot.warm,
      env: boot.env ?? {},
      instance: providerId,
    });
  }

  private async writeBoot(providerId: string, boot: MachineBoot, force = false) {
    const stable = this.bootJson(providerId, boot);
    if (!force && this.written.get(providerId) === stable) return;
    // t0 is outside the compared text: it differs on every write.
    await this.api.writeFile(providerId, GUEST.bootFile, `${stable.slice(0, -1)},"t0":${Date.now()}}`, 0o644);
    this.written.set(providerId, stable);
  }

  async pause(providerId: string): Promise<void> {
    // Read first: any call into the guest wakes a paused VM, so a repeated pause must not park again.
    const now = await this.api.getVm(providerId);
    if (!now || now.state === "paused" || now.state === "stopped") return;
    if (now.state === "running" && this.o.parkBeforePause !== false) {
      // Best effort: an agent that does not park still redials when it sees the resume.
      await this.api
        .exec(providerId, { command: `kill -USR1 "$(cat ${GUEST.pidFile})"`, timeoutMs: 5000, linuxUser: GUEST.user })
        .catch(() => {});
    }
    let state: string = now.state;
    if (state !== "pausing") {
      try {
        state = (await this.api.pauseVm(providerId)).state;
      } catch (e) {
        if (!(e instanceof ProviderError)) throw e;
        if (e.status === 404) return; // deleted meanwhile: nothing to pause
        // 409 (not running) or a lost answer: decide from the VM's state.
        const vm = await this.api.getVm(providerId);
        if (!vm) return;
        if (vm.state !== "paused" && vm.state !== "pausing" && vm.state !== "stopped") throw e;
        state = vm.state;
      }
    }
    for (let i = 0; state === "pausing" && i < 600; i++) {
      await Bun.sleep(100);
      state = (await this.api.getVm(providerId))?.state ?? "paused";
    }
    this.pausedAt.set(providerId, Date.now());
  }

  async resume(providerId: string, boot: MachineBoot, _owner?: MachineOwner, o?: ResumeHooks): Promise<void> {
    // Starting a running VM is a 200 at the provider, so a repeat is harmless.
    const asked = performance.now();
    await this.api.startVm(providerId);
    // The VM runs now: its agent sees the resume by itself and dials, so whoever waits for that link starts waiting
    // here, while the boot file below is (re)written.
    o?.started?.(performance.now() - asked);
    // The boot file is rewritten when it changed (a new control URL or env), when this process never wrote it, and
    // after every pause of this process: the rewrite says "dial now". The agent also redials when it sees a gap in
    // its clocks, but a VM restored from memory may show none (its clocks stood still while it was paused); then
    // its parked link waited for the 30 s fallback redial, the tail of a resume's link wait.
    const woke = this.pausedAt.has(providerId);
    this.pausedAt.delete(providerId);
    await this.writeBoot(providerId, boot, woke);
  }

  async snapshot(providerId: string): Promise<{ snapshotId: string }> {
    // A slug per call makes the call safe to repeat: after an unclear answer the slug tells
    // whether the snapshot was taken. (The provider answers a server fault while it is busy
    // with the VM, e.g. finishing a resize.)
    const slug = `${this.prefix}snap-${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`;
    for (let attempt = 1; ; attempt++) {
      try {
        const { snapshotId } = await this.api.snapshotVm(providerId, {
          slug,
          displayName: `cloud-ts snapshot of ${providerId}`,
          ...(this.o.snapshotTtlSeconds ? { ttlSeconds: this.o.snapshotTtlSeconds } : {}),
        });
        return { snapshotId };
      } catch (e) {
        if (!(e instanceof ProviderError) || !(e.indeterminate || e.status === 409)) throw e;
        const taken = await this.api.getSnapshot(slug);
        if (taken) return { snapshotId: taken.id };
        if (attempt >= 6) throw e;
        await Bun.sleep((this.o.retryDelayMs ?? 1000) * attempt);
      }
    }
  }

  async deleteSnapshot(snapshotId: string): Promise<void> {
    // The provider answers a server fault while a VM made from the snapshot is still being
    // deleted. A delete is safe to repeat, so retry for a while; gone counts as deleted.
    for (let attempt = 1; ; attempt++) {
      try {
        await this.api.deleteSnapshot(snapshotId);
        return;
      } catch (e) {
        if (!(e instanceof ProviderError) || !e.indeterminate) throw e;
        if (!(await this.api.getSnapshot(snapshotId))) return;
        if (attempt >= 6) throw e;
        await Bun.sleep(this.o.retryDelayMs ?? 500 * attempt);
      }
    }
  }

  async resize(providerId: string, size: MachineSize): Promise<void> {
    const vm = await this.api.getVm(providerId);
    if (!vm) throw new Error(`no VM ${providerId}`);
    const want = PROVIDER_SIZES[size];
    if (vm.resources.cpu > want.cpu || vm.resources.memory > want.memoryMiB)
      throw new Error(`resize to ${size} would shrink ${providerId}: this provider only grows a VM`);
    await this.grow(vm, size);
  }

  async exec(providerId: string, cmd: string[]): Promise<{ code: number | null; stdout: string; stderr: string }> {
    const r = await this.api.exec(providerId, { command: cmd.map(shq).join(" "), timeoutMs: 120_000, linuxUser: GUEST.user });
    return { code: r.statusCode ?? null, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
  }

  async destroy(providerId: string): Promise<void> {
    if (!providerId) return; // a machine whose create never returned an id
    this.written.delete(providerId);
    this.pausedAt.delete(providerId);
    for (let attempt = 1; ; attempt++) {
      try {
        await this.api.deleteVm(providerId);
        return;
      } catch (e) {
        if (!(e instanceof ProviderError) || !e.indeterminate) throw e;
        if (!(await this.api.getVm(providerId))) return;
        if (attempt >= 6) throw e;
        await Bun.sleep(this.o.retryDelayMs ?? 500 * attempt);
      }
    }
  }
}
