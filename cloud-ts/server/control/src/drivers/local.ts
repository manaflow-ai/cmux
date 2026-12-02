import { cpSync, lstatSync, mkdirSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import type { MachineSize } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type { MachineBoot, MachineDriver } from "./types.ts";

const MACHINE_MAIN = resolve(import.meta.dir, "../../../../apps/machine/src/main.ts");

/** Env names a machine never inherits: the control plane's own secrets. */
const CONTROL_SECRET = /^(CLOUD_TS_.*(KEY|TOKEN|SECRET|PASSWORD).*|FREESTYLE_API_KEY)$/;

/**
 * Machines as local processes, each with its own home folder. For development and for
 * measuring the platform's own overhead: "boot" is a process start, pause is SIGSTOP (memory
 * kept, as a provider's memory snapshot keeps it), resume is SIGCONT, snapshot copies the home.
 */
export class LocalDriver implements MachineDriver {
  readonly name = "local";
  readonly capabilities = { pause: true, snapshot: true, resize: true, exec: false };
  /** A process has no fixed size, so a resize is only recorded (as the size at create is). */
  readonly sizes = new Map<string, MachineSize>();
  private procs = new Map<string, ReturnType<typeof Bun.spawn>>();
  constructor(private readonly root: string) {
    mkdirSync(root, { recursive: true });
  }

  private home(id: string) {
    return join(this.root, id);
  }

  private spawn(providerId: string, boot: MachineBoot) {
    const home = this.home(providerId);
    mkdirSync(home, { recursive: true });
    // A local machine is a process of this computer and takes its environment, except the
    // control plane's own secrets (the platform model keys, the operator token, the GitHub
    // App key, the provider key): a machine never holds those.
    const inherited: Record<string, string> = {};
    for (const [k, v] of Object.entries(process.env)) if (v !== undefined && !CONTROL_SECRET.test(k)) inherited[k] = v;
    const proc = Bun.spawn(["bun", MACHINE_MAIN], {
      env: {
        ...inherited,
        BUN_OPTIONS: "",
        CLOUD_TS_LOCAL: "1",
        CLOUD_TS_CONTROL: boot.controlUrl,
        CLOUD_TS_MACHINE_ID: boot.machineId,
        CLOUD_TS_MACHINE_TOKEN: boot.token,
        CLOUD_TS_HOME: home,
        CLOUD_TS_WARM: boot.warm,
        CLOUD_TS_BOOT_T0: String(Date.now()),
        ...boot.env,
      },
      stdout: "inherit",
      stderr: "inherit",
    });
    this.procs.set(providerId, proc);
  }

  async create(opts: { size: MachineSize; boot: MachineBoot; snapshot?: string }) {
    const providerId = newId("lm");
    if (opts.snapshot) cpSync(join(this.root, "_snapshots", opts.snapshot), this.home(providerId), { recursive: true });
    this.sizes.set(providerId, opts.size);
    this.spawn(providerId, opts.boot);
    return { providerId };
  }

  async pause(providerId: string) {
    this.procs.get(providerId)?.kill("SIGSTOP");
  }

  async resume(providerId: string, boot: MachineBoot) {
    const p = this.procs.get(providerId);
    if (p && p.exitCode === null && !p.killed) p.kill("SIGCONT");
    else this.spawn(providerId, boot); // process gone (control restarted): cold boot from disk
  }

  async snapshot(providerId: string) {
    const snapshotId = newId("snap");
    // A disk snapshot holds files only: skip live sockets and pipes, which cpSync cannot copy.
    const plain = (src: string) => {
      const st = lstatSync(src, { throwIfNoEntry: false });
      return !st || !(st.isSocket() || st.isFIFO());
    };
    cpSync(this.home(providerId), join(this.root, "_snapshots", snapshotId), { recursive: true, filter: plain });
    return { snapshotId };
  }

  async deleteSnapshot(snapshotId: string) {
    rmSync(join(this.root, "_snapshots", snapshotId), { recursive: true, force: true });
  }

  async resize(providerId: string, size: MachineSize) {
    this.sizes.set(providerId, size);
  }

  async destroy(providerId: string) {
    this.sizes.delete(providerId);
    const p = this.procs.get(providerId);
    if (p) {
      p.kill("SIGCONT");
      p.kill("SIGTERM");
    }
    this.procs.delete(providerId);
    rmSync(this.home(providerId), { recursive: true, force: true });
  }

  shutdown() {
    for (const p of this.procs.values()) {
      p.kill("SIGCONT");
      p.kill("SIGTERM");
    }
  }
}
