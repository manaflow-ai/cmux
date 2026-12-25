/**
 * Freestyle plumbing for the cmux VM image scripts: the client, a resource
 * ledger (every VM and snapshot id the moment it exists, so cleanup deletes
 * exactly what this run made), and logged guest steps.
 */
import { randomUUID } from "node:crypto";
import { appendFileSync, mkdirSync, readFileSync, existsSync } from "node:fs";
import path from "node:path";
import { Freestyle } from "freestyle";
import { installCapacityRetry } from "./capacity";
import { guestShellProblems } from "./shell-check";
import { detachedExec, type DetachedExecOptions, type DetachedExecVm } from "./detached-exec";

export const BUILD_ENV = {
  PATH: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
  DEBIAN_FRONTEND: "noninteractive",
  LANG: "C.UTF-8",
};
/** The exec API starts with an empty $HOME; installers read it. */
const HOME_PREFIX = 'export HOME="${HOME:-$(getent passwd $(id -u) | cut -d: -f6)}"';
/** The exec API caps one call at 5 minutes. */
export const STEP_TIMEOUT_MS = 300_000;

/**
 * What a step's error adds when the step ran out of time (status 124 from the guest's `timeout` or the exec cap, 137
 * after its kill), so bake.ts can tell a stalled builder (isStallError) from a step that failed on its own.
 */
export const timedOutSuffix = (code: number) => (code === 124 || code === 137 ? ` (status ${code}, timed out)` : "");

/**
 * FREESTYLE_API_KEY, or FREESTYLE_API_KEY_FILE (a path; the key is read here and never
 * printed), so an operator passes the key by path instead of through a shell variable.
 */
export function freestyleApiKey(env: Record<string, string | undefined> = process.env): string {
  if (env.FREESTYLE_API_KEY) return env.FREESTYLE_API_KEY;
  const file = env.FREESTYLE_API_KEY_FILE;
  if (file) {
    const key = readFileSync(file, "utf8").trim();
    if (key) return key;
    throw new Error("FREESTYLE_API_KEY_FILE is empty");
  }
  throw new Error("set FREESTYLE_API_KEY or FREESTYLE_API_KEY_FILE");
}

/** The image scripts' client; a capacity answer to any of its calls is retried (capacity.ts). */
export function freestyleClient(): Freestyle {
  const apiKey = freestyleApiKey();
  const baseUrl = process.env.FREESTYLE_API_URL?.trim() || undefined;
  return installCapacityRetry(new Freestyle({ apiKey, baseUrl }));
}

export type Vm = Awaited<ReturnType<Freestyle["vms"]["create"]>>["vm"];

export const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** Append-only ledger: `id\tkind\tname\tISO time\tstatus`. */
export class Ledger {
  constructor(readonly file: string) {
    mkdirSync(path.dirname(file), { recursive: true });
  }
  record(id: string, kind: "vm" | "snapshot", name: string, status = "created"): void {
    appendFileSync(this.file, `${id}\t${kind}\t${name}\t${new Date().toISOString()}\t${status}\n`);
  }
  /** Ids created and not yet recorded as deleted, newest last. */
  live(): Array<{ id: string; kind: "vm" | "snapshot"; name: string }> {
    if (!existsSync(this.file)) return [];
    const state = new Map<string, { id: string; kind: "vm" | "snapshot"; name: string; status: string }>();
    for (const line of readFileSync(this.file, "utf8").split("\n")) {
      const [id, kind, name, , status] = line.split("\t");
      if (!id || (kind !== "vm" && kind !== "snapshot")) continue;
      state.set(id, { id, kind, name, status });
    }
    return [...state.values()].filter((row) => row.status !== "deleted" && row.status !== "kept").map(({ id, kind, name }) => ({ id, kind, name }));
  }
}

/** Branch resources must carry the cmuxnp-dev- prefix; only a promotion run may pass allowUnprefixed. */
export function assertResourceName(name: string, allowUnprefixed = false): void {
  if (!allowUnprefixed && !name.startsWith("cmuxnp-dev-")) throw new Error(`resource name ${name} must start with cmuxnp-dev-`);
}

type LiveVm = { vm: Vm; vmId: string; name: string; ledger: Ledger };
const liveVms = new Map<string, LiveVm>();
let signalCleanupInstalled = false;
let signalCleanupStarted = false;

/** Remembers a VM this process created until deleteVm runs; a signal deletes what is left. */
export function trackLiveVm(entry: LiveVm): void {
  liveVms.set(entry.vmId, entry);
  if (signalCleanupInstalled) return;
  signalCleanupInstalled = true;
  // finally blocks do not run when a signal ends the process (a local `timeout`, Ctrl-C).
  for (const signal of ["SIGTERM", "SIGINT", "SIGHUP"] as const) {
    process.once(signal, () => {
      if (signalCleanupStarted) return;
      signalCleanupStarted = true;
      void deleteLiveVms()
        .catch((error) => console.error(`image VM signal cleanup incomplete: ${String(error)}`))
        .finally(() => process.exit(128 + (signal === "SIGINT" ? 2 : signal === "SIGHUP" ? 1 : 15)));
    });
  }
}

/** Try every tracked VM, retry failed deletes once, and report any exact ids still live. */
export async function deleteLiveVms(): Promise<string[]> {
  const deleted: string[] = [];
  const failed: string[] = [];
  for (const entry of [...liveVms.values()]) {
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        await deleteVm(entry.vm, entry.vmId, entry.name, entry.ledger);
        deleted.push(entry.vmId);
        break;
      } catch {
        if (attempt === 0) await sleep(250);
        else failed.push(entry.vmId);
      }
    }
  }
  if (failed.length) throw new Error(`image VM cleanup failed; still tracked: ${failed.join(", ")}`);
  return deleted;
}

/** Network idleness after which Freestyle pauses a harness VM (at most 300 s). */
export const HARNESS_IDLE_TIMEOUT_SECONDS = 300;

/** One inline edge rule at create, as a product create carries it (web/services/vms/drivers/freestyle.ts freestyleEdgeRules). */
export type CreateTlsRule = {
  action: "allow";
  domain: string;
  source: Record<string, never>;
  destination: { host: string; port: number };
  transform: Array<{ headers: Record<string, string> }>;
};

export async function createVm(fs: Freestyle, ledger: Ledger, options: { name: string; snapshotId: string; allowUnprefixed?: boolean; tlsRules?: CreateTlsRule[]; metadata?: Record<string, string> }): Promise<{ vm: Vm; vmId: string; createMs: number; t0: number }> {
  assertResourceName(options.name, options.allowUnprefixed);
  const t0 = Date.now();
  const { vm, vmId } = await fs.vms.create({
    snapshotId: options.snapshotId,
    displayName: options.name,
    // Outbound-only: the bake downloads its inputs; nothing dials in.
    firewall: { rules: [{ action: "allow", source: {}, destination: { public: true } }] },
    // A run that dies without cleanup (lost laptop, killed harness) must not
    // leave a VM running: Freestyle pauses it after this much network idleness
    // (Lawrence, 2026-10-07). Product machines are created by CloudDO with -1.
    idleTimeoutSeconds: HARNESS_IDLE_TIMEOUT_SECONDS,
    ...(options.tlsRules?.length ? { tls: { rules: options.tlsRules } } : {}),
    ...(options.metadata ? { metadata: options.metadata } : {}),
  });
  const createMs = Date.now() - t0;
  ledger.record(vmId, "vm", options.name);
  trackLiveVm({ vm, vmId, name: options.name, ledger });
  return { vm, vmId, createMs, t0 };
}

/**
 * Waits before each retry of a builder create the provider answered with a server error (HTTP 5xx).
 * Four attempts with 100 seconds of scheduled backoff.
 */
export const CREATE_SERVER_ERROR_RETRY_DELAYS_MS: readonly number[] = [10_000, 30_000, 60_000];

export type CreateRetryDeps = { sleep?: (ms: number) => Promise<void>; log?: (line: string) => void; delaysMs?: readonly number[]; attemptPrefix?: string };

const serverErrorStatus = (error: unknown): number | undefined => {
  const status = (error as { status?: unknown } | null)?.status;
  return typeof status === "number" && status >= 500 && status <= 599 ? status : undefined;
};

/** The metadata key that names one create attempt, so a VM a failed create made anyway is found by exact match. */
export const CREATE_ATTEMPT_KEY = "cmux-image-create-attempt";

/**
 * A server error says nothing about whether the create ran, and a 502 or 504 can answer while the provider still
 * boots the VM. So the attempt's own VM, found only by its CREATE_ATTEMPT_KEY value (unique to this process and
 * attempt, so never another run's builder of the same layer slug), is recorded in the ledger and deleted (see
 * createVmRetrying for when it looks). A failed lookup is logged; the VM's idle
 * timeout pauses it and the ledger row (when it was found) lets cleanup.ts delete it.
 */
async function deleteAttemptVms(fs: Freestyle, ledger: Ledger, name: string, attemptId: string, log: (line: string) => void, swept: Set<string>): Promise<void> {
  try {
    const { vms } = await fs.vms.list({ metadata: `${CREATE_ATTEMPT_KEY}:${attemptId}`, limit: 100 });
    for (const vm of vms) {
      // swept: a VM an earlier sweep deleted that the list still shows is not deleted again.
      if (vm.metadata?.[CREATE_ATTEMPT_KEY] !== attemptId || liveVms.has(vm.id) || swept.has(vm.id)) continue;
      ledger.record(vm.id, "vm", name);
      try {
        await fs.vms.delete(vm.id);
      } catch (error) {
        if ((error as { status?: unknown } | null)?.status !== 404) throw error;
      }
      ledger.record(vm.id, "vm", name, "deleted");
      swept.add(vm.id);
      log(`PROVIDER ERROR: deleted ${vm.id}, a VM the failed create of ${name} made anyway`);
    }
  } catch (error) {
    log(`PROVIDER ERROR: could not check for a VM the failed create of ${name} made: ${String(error).slice(0, 200)}`);
  }
}

/**
 * createVm for an image builder: a server error is retried (CREATE_SERVER_ERROR_RETRY_DELAYS_MS), each attempt
 * tagged with its own CREATE_ATTEMPT_KEY so a VM a failed attempt made is deleted (deleteAttemptVms); any other
 * error goes to the caller at once. The smoke keeps plain createVm: it replaces an unfinished clone itself
 * (smoke.ts measureCloneRetrying) and must not fold a retry into its create latency.
 */
export async function createVmRetrying(
  fs: Freestyle,
  ledger: Ledger,
  options: { name: string; snapshotId: string; allowUnprefixed?: boolean },
  deps: CreateRetryDeps = {},
): Promise<{ vm: Vm; vmId: string; createMs: number; t0: number }> {
  const delays = deps.delaysMs ?? CREATE_SERVER_ERROR_RETRY_DELAYS_MS;
  const log = deps.log ?? ((line: string) => console.log(line));
  const wait = deps.sleep ?? sleep;
  const run = deps.attemptPrefix ?? randomUUID();
  // Every failed attempt's tag is checked again at each later lookup and once after the create that worked: a VM a
  // 502 or 504 still booted can show up after its own attempt's lookup.
  const failed: string[] = [];
  const swept = new Set<string>();
  const sweep = async () => {
    for (const id of failed) await deleteAttemptVms(fs, ledger, options.name, id, log, swept);
  };
  for (let attempt = 0; ; attempt++) {
    const attemptId = `${run}-${attempt}`;
    let created: Awaited<ReturnType<typeof createVm>>;
    try {
      created = await createVm(fs, ledger, { ...options, metadata: { [CREATE_ATTEMPT_KEY]: attemptId } });
    } catch (error) {
      const status = serverErrorStatus(error);
      if (status === undefined) {
        // A refusal after a server error still deletes the VM an earlier attempt made.
        await sweep();
        throw error;
      }
      failed.push(attemptId);
      if (attempt >= delays.length) {
        log(`PROVIDER ERROR: create ${options.name} from ${options.snapshotId} answered ${status}; exhausted ${attempt + 1} attempts`);
        await sweep();
        throw error;
      }
      log(`PROVIDER ERROR: create ${options.name} from ${options.snapshotId} answered ${status} (${String(error).slice(0, 200)}); retry ${attempt + 1}/${delays.length} in ${(delays[attempt] / 1000).toFixed(0)}s`);
      await wait(delays[attempt]);
      await sweep();
      continue;
    }
    await sweep();
    return created;
  }
}

/** Waits before each retry of a delete the provider answered 5xx, or that timed out: 4 tries over 35 s. */
export const DELETE_RETRY_DELAYS_MS: readonly number[] = [5_000, 10_000, 20_000];

// A provider 5xx on delete (run 44112930938: 503 INTERNAL_ERROR after a smoke whose checks all passed) is
// retried: a delete is idempotent, and 404 below already reads a lost success as gone. Any other error, and a
// 5xx that outlasts the delays, goes to the caller with the VM still tracked, as before. A delete the client gave
// up on (TimeoutError, no status: run 45829777164's smoke failed in its cleanup after its checks passed) is retried
// the same way: the provider may have done it, and the next try reads that as 404.
export async function deleteVm(
  vm: Vm, vmId: string, name: string, ledger: Ledger,
  deps: { sleep?: (ms: number) => Promise<unknown>; delaysMs?: readonly number[] } = {},
): Promise<void> {
  const delays = deps.delaysMs ?? DELETE_RETRY_DELAYS_MS;
  for (let attempt = 0; ; attempt++) {
    try {
      await vm.delete();
      break;
    } catch (error) {
      const status = (error as { status?: unknown } | null)?.status;
      // A prior delete may have succeeded before its response was lost.
      if (status === 404) break;
      const timedOut = (error as { name?: unknown } | null)?.name === "TimeoutError";
      if (((typeof status === "number" && status >= 500) || timedOut) && attempt < delays.length) {
        await (deps.sleep ?? sleep)(delays[attempt]);
        continue;
      }
      ledger.record(vmId, "vm", name, `delete-failed ${String(error).slice(0, 80)}`);
      throw error;
    }
  }
  // Retire only after the provider has answered deleted/already-gone AND
  // the ledger records that outcome. A failed ledger write remains retryable.
  ledger.record(vmId, "vm", name, "deleted");
  liveVms.delete(vmId);
}

/** Polls a trivial exec until the guest answers; returns ms since t0. */
export async function firstExec(vm: Vm, t0: number, budgetMs = 60_000): Promise<number> {
  const deadline = Date.now() + budgetMs;
  while (Date.now() < deadline) {
    try {
      const r = await vm.exec({ command: "true", timeoutMs: 10_000 });
      if ((r.statusCode ?? 1) === 0) return Date.now() - t0;
    } catch {
      // not ready yet
    }
    await sleep(50);
  }
  throw new Error("guest never answered an exec");
}

export type ExecResult = { code: number; stdout: string; stderr: string; ms: number };

/**
 * What the guest's disk and CPU look like right now, in one line: IO/CPU/memory pressure, vmstat's blocked and
 * iowait columns, and a timed O_DIRECT read of a large file (a read the page cache cannot answer). Rolls 46107492079
 * (clean past the 300 s cap; identity-final 193 s against about 1 s) and 46100096471 stalled on builders and clones
 * booted from a snapshot, while builders built from scratch ran fast; this line tells a disk the provider is still
 * filling in (high io pressure, slow dd) from a busy CPU or a noisy host. Bounded, and it never fails a step.
 */
export const IO_PROBE_COMMAND = [
  `echo "psi_io $(tr '\\n' ' ' </proc/pressure/io 2>/dev/null)"`,
  `echo "psi_cpu $(head -n1 /proc/pressure/cpu 2>/dev/null)"`,
  `echo "psi_mem $(head -n1 /proc/pressure/memory 2>/dev/null)"`,
  `timeout 5 vmstat 1 2 2>/dev/null | tail -n1 | awk '{print "vmstat r=" $1 " b=" $2 " wa=" $16 " st=" $17}'`,
  `f=$(timeout 5 find /opt/cmux /usr/lib -xdev -type f -size +40M 2>/dev/null | head -n1)`,
  `if [ -n "$f" ]; then s=$(date +%s%N); timeout 10 dd if="$f" of=/dev/null bs=1M count=32 iflag=direct 2>/dev/null || true; e=$(date +%s%N); echo "dd_direct_32M_ms $(( (e - s) / 1000000 )) $f"; else echo "dd_direct none"; fi`,
].join("; ");

/** A step this slow logs an IO_PROBE line after it (the green roll's slowest plain step is under 60 s). */
export const SLOW_STEP_PROBE_SECS = 60;
/** At most this many probes per log, so a VM that stalls everywhere adds seconds, not minutes. */
export const IO_PROBE_LIMIT = 8;

/** The IO_PROBE_COMMAND line; an error or timeout comes back as text, never thrown. */
export async function ioProbe(vm: Vm, timeoutMs = 30_000): Promise<string> {
  try {
    const r = await run(vm, IO_PROBE_COMMAND, timeoutMs);
    const out = r.stdout.trim().split("\n").filter(Boolean).join(" | ");
    return `${out || "no output"} (status=${r.code} ${(r.ms / 1000).toFixed(1)}s)`;
  } catch (error) {
    return `probe failed: ${String(error).slice(0, 200)}`;
  }
}

/**
 * What the guest is stuck on, in one line, after a step hit its time cap (status 124) or the client's TimeoutError.
 * Rolls 46107492079 (clean, then a TimeoutError after acpmux-harness-checks) and 46114210062 (drop-cache-warm-bind-path:
 * `sync && drop_caches && cat`, 301 s) hung on the final builder while IO_PROBE read it idle (vmstat b=0 wa=0, empty
 * psi), which an IO stall would not show and a process sleeping on a dead FUSE daemon or a lock would. So: FUSE mounts
 * and their waiting requests, dirty and writeback memory (what `sync` waits for), every user process's state and
 * wait channel, and the kernel stack of each one not parked in an ordinary idle wait. Bounded at 20 s in the guest.
 */
export const HANG_SNAPSHOT_COMMAND = [
  `echo "fuse_mounts $(grep -E ' fuse(\\.|blk| )' /proc/mounts 2>/dev/null | awk '{print $3 ":" $2}' | tr '\\n' ' ')"`,
  `echo "fuse_waiting $(for c in /sys/fs/fuse/connections/*; do [ -r "$c/waiting" ] && printf '%s=%s ' "\${c##*/}" "$(cat "$c/waiting")"; done)"`,
  `echo "mem $(grep -E '^(Dirty|Writeback):' /proc/meminfo 2>/dev/null | tr -s ' ' | tr '\\n' ' ')"`,
  `ps -eo pid=,ppid=,stat=,wchan:32=,etime=,args= 2>/dev/null | awk '$2 != 2 && $1 != 2 { $0 = substr($0, 1, 200); print "ps " $0 }' | head -n 80`,
  // The wchan read is the shell's own `read`, not `$(cat ...)`: almost every process takes the `continue` branch,
  // so the walk forks nothing for it. With a fork per process the walk took past 30 s on a busy CI runner and
  // timed out web/tests/vm-image-hang-snapshot.test.ts (cmux#81535, job 151043709608).
  `for d in /proc/[0-9]*; do p=\${d##*/}; w=; read -r w < "$d/wchan" 2>/dev/null; case "$w" in ""|0|do_epoll_wait|ep_poll|do_select|do_sys_poll|hrtimer_nanosleep|do_wait|kernel_wait4|pipe_read|futex_wait_queue|unix_stream_read_generic|do_sigtimedwait|wait_woken|inet_csk_accept|sigsuspend|__skb_wait_for_more_packets|worker_thread|kthreadd|smpboot_thread_fn|rescuer_thread) continue;; esac; [ "$(awk '{print $4}' "$d/stat" 2>/dev/null)" = 2 ] && continue; echo "stack $p $(tr '\\0' ' ' < "$d/cmdline" 2>/dev/null | cut -c1-120) :: $(head -n 12 "$d/stack" 2>/dev/null | awk '{print $2}' | tr '\\n' ' ')"; done 2>/dev/null | head -n 20`,
].join("; ");

/** At most this many hang snapshots per log: the first hang is the one that tells. */
export const HANG_SNAPSHOT_LIMIT = 2;

/** HANG_SNAPSHOT_COMMAND's output, lines joined by " | "; an error or timeout comes back as text, never thrown. */
export async function hangSnapshot(vm: Vm, timeoutMs = 25_000): Promise<string> {
  try {
    const r = await run(vm, `timeout -k 2 20 sh -c ${sq(HANG_SNAPSHOT_COMMAND)}`, timeoutMs);
    const out = r.stdout.trim().split("\n").filter(Boolean).join(" | ");
    return `${out || "no output"} (status=${r.code} ${(r.ms / 1000).toFixed(1)}s)`;
  } catch (error) {
    return `snapshot failed: ${String(error).slice(0, 200)}`;
  }
}

function sq(s: string): string {
  return `'${s.replace(/'/g, `'\\''`)}'`;
}

function isClientTimeout(error: unknown): boolean {
  return (error as { name?: unknown } | null)?.name === "TimeoutError" || /\bTimeoutError\b/.test(String(error));
}

export async function run(vm: Vm, command: string, timeoutMs = STEP_TIMEOUT_MS, user = "root"): Promise<ExecResult> {
  const t0 = Date.now();
  const r = await vm.exec({ command: `${HOME_PREFIX} && ${command}`, env: BUILD_ENV, timeoutMs, linuxUser: user });
  return { code: r.statusCode ?? 124, stdout: r.stdout ?? "", stderr: r.stderr ?? "", ms: Date.now() - t0 };
}

let heldSeq = 0;

/**
 * A command that holds for a minute or more by design (the smoke's daemon holds): run detached with short polls
 * (detached-exec.ts), not one exec held open for its whole length. Roll 46106332407 (2026-11-28) lost its smoke
 * to `TimeoutError: The operation timed out.` about 7 min into the 60 s boot hold, with the provider answering 503
 * on the same VM's delete: the client's background-request poll of that one long exec went unanswered. A lost poll
 * here costs one poll. Same result shape as run(); `label` names the guest dir and the error.
 */
export async function runHeld(
  vm: Pick<Vm, "exec">, label: string, command: string, budgetMs: number,
  options: { user?: string; root?: string; poll?: Pick<DetachedExecOptions, "firstPollMs" | "maxPollMs" | "graceMs" | "outageMs" | "callMs"> } = {},
): Promise<ExecResult> {
  const dir = `${options.root ?? "/root/.cmux-held"}/${label.replace(/[^a-z0-9-]/gi, "-")}-${process.pid}-${++heldSeq}`;
  try {
    return await detachedExec(vm as DetachedExecVm, command, { dir, budgetMs, env: BUILD_ENV, linuxUser: options.user ?? "root", prefix: HOME_PREFIX, ...options.poll });
  } catch (error) {
    throw new Error(`${label}: ${String(error)}`);
  }
}

/** Logged steps; a failed step throws with its output tail. */
export class StepLog {
  readonly steps: Array<{ label: string; secs: number }> = [];
  private ioProbes = 0;
  private hangSnapshots = 0;
  /** Waits between reads of a step's recorded result when a read fails outright (recoverStepResult). */
  recoverWaitsMs: number[] = [1_000, 3_000, 8_000];
  constructor(readonly logFile: string) {
    mkdirSync(path.dirname(logFile), { recursive: true });
  }
  log(line: string): void {
    console.log(line);
    appendFileSync(this.logFile, `${line}\n`);
  }
  /** Logs `IO_PROBE [label] why :: ...` (IO_PROBE_COMMAND), up to IO_PROBE_LIMIT per log. */
  async logIoProbe(vm: Vm, label: string, why: string): Promise<void> {
    if (this.ioProbes >= IO_PROBE_LIMIT) return;
    this.ioProbes++;
    this.log(`IO_PROBE [${label}] ${why} :: ${await ioProbe(vm)}`);
  }

  /** Logs `HANG_SNAPSHOT [label] why :: ...` (HANG_SNAPSHOT_COMMAND), up to HANG_SNAPSHOT_LIMIT per log. */
  async logHangSnapshot(vm: Vm, label: string, why: string): Promise<void> {
    if (this.hangSnapshots >= HANG_SNAPSHOT_LIMIT) return;
    this.hangSnapshots++;
    this.log(`HANG_SNAPSHOT [${label}] ${why} :: ${await hangSnapshot(vm)}`);
  }

  async step(vm: Vm, label: string, command: string, timeoutMs = STEP_TIMEOUT_MS): Promise<string> {
    // The guest runs it with /bin/sh (dash): refuse here, in a second, what would fail there after the layers before it.
    const shellCheck = guestShellProblems(command);
    for (const s of shellCheck.suspect) this.log(`WARN [${label}] ${s}`);
    if (shellCheck.refused.length > 0) {
      this.log(`STEP FAILED [${label}] before it ran: the guest's /bin/sh refuses it:\n${shellCheck.refused.join("\n")}`);
      throw new Error(`step ${label} failed: not /bin/sh`);
    }
    const t0 = Date.now();
    const dir = `${STEP_RESULT_ROOT}/${label.replace(/[^a-z0-9-]/gi, "-")}-${process.pid}-${++stepSeq}`;
    let r: ExecResult;
    try {
      r = await run(vm, recordedStepCommand(dir, command), timeoutMs);
    } catch (error) {
      if (!isClientTimeout(error)) throw error;
      // The exec's answer may be lost while the guest finished: its recorded result decides, not the lost answer.
      const recovered = await this.recoverStepResult(vm, label, dir, t0, `the client's TimeoutError`);
      if (!recovered) {
        await this.logHangSnapshot(vm, label, `after the client's TimeoutError at ${((Date.now() - t0) / 1000).toFixed(1)}s`);
        throw error;
      }
      r = recovered;
    }
    if (r.code === 124) r = (await this.recoverStepResult(vm, label, dir, t0, "status=124")) ?? r;
    const secs = r.ms / 1000;
    this.steps.push({ label, secs });
    if (r.code === 124) await this.logHangSnapshot(vm, label, `after status=124 ${secs.toFixed(1)}s`);
    appendFileSync(this.logFile, `--- [${label}] status=${r.code} ${secs.toFixed(1)}s\n${r.stdout}\n--- stderr\n${r.stderr.slice(-3000)}\n`);
    if (r.code !== 0 || secs >= SLOW_STEP_PROBE_SECS) await this.logIoProbe(vm, label, `after status=${r.code} ${secs.toFixed(1)}s`);
    if (r.code !== 0) {
      this.log(`STEP FAILED [${label}] status=${r.code} (${secs.toFixed(1)}s)\nstdout: ${r.stdout.slice(-3000)}\nstderr: ${r.stderr.slice(-3000)}`);
      throw new Error(`step ${label} failed${timedOutSuffix(r.code)}`);
    }
    this.log(`ok [${label}] ${secs.toFixed(1)}s :: ${r.stdout.trim().split("\n").slice(-3).join(" | ")}`);
    return r.stdout;
  }

  /**
   * The result a step recorded in the guest (recordedStepCommand) after its exec came back as status 124 or the
   * client's TimeoutError: roll 46181977393's drop-cache-warm-bind-path (3-41 s on green rolls) came back as status
   * 124 at the 300 s exec cap while its HANG_SNAPSHOT showed nothing of it running (no FUSE mount, 88 kB dirty), so the
   * guest had finished and only the exec's answer was lost. A read that answers decides (null when the guest recorded
   * no status: the step really ran out of time, or never started); one that fails outright is tried again after each of
   * recoverWaitsMs.
   */
  async recoverStepResult(vm: Vm, label: string, dir: string, t0: number, why: string): Promise<ExecResult | null> {
    for (let attempt = 0; ; attempt++) {
      try {
        const read = await run(vm, `cat ${dir}/status 2>/dev/null && cat ${dir}/out && echo ${DETACHED_STDERR_MARK} && tail -c 3000 ${dir}/err`, DETACHED_CALL_MS);
        const [head = "", ...rest] = read.stdout.split("\n");
        if (read.code !== 0 || !/^\d+$/.test(head.trim()) || !read.stdout.includes(DETACHED_STDERR_MARK)) return null;
        const [stdout, stderr = ""] = rest.join("\n").split(`${DETACHED_STDERR_MARK}\n`);
        const code = Number(head.trim());
        this.log(`RECOVERED [${label}] after ${why}: the guest recorded status=${code}; the exec's answer was lost`);
        return { code, stdout, stderr, ms: Date.now() - t0 };
      } catch {
        // A read that failed outright is the provider's: try again after a short wait, a bounded number of times.
        const wait = this.recoverWaitsMs[attempt];
        if (wait === undefined) return null;
        await sleep(wait);
      }
    }
  }

  /**
   * A step that may outlast one exec call: the guest runs it detached under `timeout`, writing its output and status
   * into `dir`, and short execs poll for the status. One exec-await held open for minutes fails two ways (rolls
   * 45779971043: status 124 at the 300 s exec cap; 45829777164 and 45883186922: the client's TimeoutError after its
   * background-request poll went unanswered), so a poll that errors or times out is tried again until the budget is
   * spent. The guest's own `timeout` ends the command at budgetMs (status 124, "step X failed"); a step that took more
   * than half its budget logs SLOW_STEP so the workflow can warn before the bound is reached.
   */
  async detachedStep(
    vm: Vm, label: string, command: string,
    options: { dir: string; budgetMs: number; pollMs?: number; sleep?: (ms: number) => Promise<unknown>; now?: () => number; wake?: () => Promise<unknown> },
  ): Promise<string> {
    const shellCheck = guestShellProblems(command);
    for (const s of shellCheck.suspect) this.log(`WARN [${label}] ${s}`);
    if (shellCheck.refused.length > 0) {
      this.log(`STEP FAILED [${label}] before it ran: the guest's /bin/sh refuses it:\n${shellCheck.refused.join("\n")}`);
      throw new Error(`step ${label} failed: not /bin/sh`);
    }
    const now = options.now ?? Date.now;
    const wait = options.sleep ?? sleep;
    const pollMs = options.pollMs ?? DETACHED_POLL_MS;
    const { dir } = options;
    const budgetSecs = Math.ceil(options.budgetMs / 1000);
    const script = Buffer.from(command).toString("base64");
    const t0 = now();
    const start = await run(vm, [
      `mkdir -p ${dir}`,
      `rm -f ${dir}/status ${dir}/out ${dir}/err`,
      `printf %s ${script} | base64 -d > ${dir}/cmd.sh`,
      `{ nohup setsid sh -c 'timeout -k 10 ${budgetSecs} sh ${dir}/cmd.sh > ${dir}/out 2> ${dir}/err; echo $? > ${dir}/status' > /dev/null 2>&1 < /dev/null & }`,
      "echo started",
    ].join(" && "), DETACHED_CALL_MS);
    if (start.code !== 0 || !start.stdout.includes("started")) {
      this.log(`STEP FAILED [${label}] did not start: status=${start.code} ${start.stderr.slice(-3000)}`);
      throw new Error(`step ${label} failed: did not start`);
    }
    // The guest ends the command at the budget; the grace covers its kill, the status write and a slow poll.
    const deadline = t0 + options.budgetMs + DETACHED_GRACE_MS;
    let pollError: unknown;
    let failedPolls = 0;
    for (;;) {
      await wait(pollMs);
      let status = "";
      try {
        status = (await run(vm, `cat ${dir}/status 2>/dev/null || true`, DETACHED_CALL_MS)).stdout.trim();
        pollError = undefined;
        failedPolls = 0;
      } catch (error) {
        pollError = error;
        // A run of failed polls may be a paused or stopped VM rather than a blip (roll 46078031124: every poll of the
        // sbom step failed for its whole budget, then each retry's first exec): ask the provider and start it.
        if (++failedPolls % DETACHED_WAKE_AFTER_FAILED_POLLS === 0 && options.wake) {
          try {
            await options.wake();
          } catch (wakeError) {
            this.log(`WARN [${label}] wake after ${failedPolls} failed polls: ${String(wakeError)}`);
          }
        }
      }
      if (status !== "") {
        const r = await run(vm, `cat ${dir}/out; echo ${DETACHED_STDERR_MARK}; tail -c 3000 ${dir}/err`, DETACHED_CALL_MS);
        const [stdout, stderr = ""] = r.stdout.split(`${DETACHED_STDERR_MARK}\n`);
        const code = Number(status);
        const secs = (now() - t0) / 1000;
        this.steps.push({ label, secs });
        appendFileSync(this.logFile, `--- [${label}] status=${code} ${secs.toFixed(1)}s (detached, budget ${budgetSecs}s)\n${stdout}\n--- stderr\n${stderr}\n`);
        if (code !== 0) {
          const why = code === 124 || code === 137 ? ` (its ${budgetSecs} s budget ran out)` : "";
          this.log(`STEP FAILED [${label}] status=${code}${why} (${secs.toFixed(1)}s)\nstdout: ${stdout.slice(-3000)}\nstderr: ${stderr.slice(-3000)}`);
          throw new Error(`step ${label} failed${timedOutSuffix(code)}`);
        }
        if (secs * 1000 > options.budgetMs / 2) this.log(`SLOW_STEP [${label}] ${secs.toFixed(1)}s of its ${budgetSecs}s budget`);
        this.log(`ok [${label}] ${secs.toFixed(1)}s :: ${stdout.trim().split("\n").slice(-3).join(" | ")}`);
        return stdout;
      }
      if (now() > deadline) {
        // Polls that answered without a status mean the guest lost the command; polls that kept failing are the
        // provider's, and go to the caller as that error (inventory.ts retries a cut or timed-out connection).
        if (pollError !== undefined) throw pollError;
        this.log(`STEP FAILED [${label}] no status after ${((now() - t0) / 1000).toFixed(1)}s (budget ${budgetSecs}s)`);
        throw new Error(`step ${label} failed: no status (timed out)`);
      }
    }
  }
}

/** Where each plain step records its status, stdout and stderr in the guest (recordedStepCommand). */
export const STEP_RESULT_ROOT = "/root/.cmux-step";
let stepSeq = 0;

/**
 * A plain step as the guest runs it: the command in a subshell (an `exit` in it still records), its status, stdout
 * and stderr written under `dir`, then printed and returned as before. So a step whose exec answer is lost (status 124
 * at the cap, or the client's TimeoutError) is read back from the guest instead of failing (recoverStepResult). Output
 * goes to files, so a background child that inherits it no longer holds the exec open.
 */
export function recordedStepCommand(dir: string, command: string): string {
  return `mkdir -p ${dir} && rm -f ${dir}/status && ( ${command}\n) > ${dir}/out 2> ${dir}/err < /dev/null; s=$?; echo $s > ${dir}/status; cat ${dir}/out; cat ${dir}/err >&2; exit $s`;
}

/** One poll or start call of a detached step: short, so a provider blip costs one poll, not the step. */
export const DETACHED_CALL_MS = 30_000;
export const DETACHED_POLL_MS = 10_000;
export const DETACHED_GRACE_MS = 60_000;
/** Failed polls in a row (DETACHED_POLL_MS + DETACHED_CALL_MS each, about a minute for 2) before detachedStep's wake. */
export const DETACHED_WAKE_AFTER_FAILED_POLLS = 2;

/**
 * Reads the VM's provider state and starts it when it is not running: createVm gives every harness VM a
 * HARNESS_IDLE_TIMEOUT_SECONDS network-idle pause, and a builder kept for the inventory runs a long detached scan
 * with nothing on the network. Logs the state either way, so an unreachable guest names its cause in the log.
 * Returns the state it found.
 */
export async function wakeVm(vm: Pick<Vm, "data" | "start">, log: (line: string) => void, label: string): Promise<string> {
  const state = String((await vm.data()).state);
  if (state === "running" || state === "starting") {
    log(`VM_STATE [${label}] ${state}`);
    return state;
  }
  log(`VM_STATE [${label}] ${state}: starting it`);
  const after = await vm.start();
  log(`VM_STATE [${label}] after start: ${String(after?.state ?? "unknown")}`);
  return state;
}
const DETACHED_STDERR_MARK = "--cmux-detached-stderr--";

export function argValue(name: string, argv = process.argv): string | undefined {
  const index = argv.indexOf(name);
  return index >= 0 ? argv[index + 1] : undefined;
}

export const hasFlag = (name: string, argv = process.argv) => argv.includes(name);
