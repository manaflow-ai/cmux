import { SIZES, type MachineInfo, type MachineState, type ThreadInfo } from "@cloud-ts/protocol";

// The person's Cloud v2 machines as cmux's machine list reads them (the app's `cloudMachine.list` rows:
// webviews acpmux cloudMachines.ts), and the three things its menu does to one: resume, pause, delete.
// The composer asks through the chat option `cloud_machines` (extras.ts), and a chat started in no folder
// is told the list unasked, as it is told the repository picker.

/** A machine's stage in the words cmux's list has (`CloudMachineStage`). */
export type MachineStage = "ready" | "paused" | "requesting" | "creating" | "booting" | "failed";

/** One row of `_meta["cmux.cloud"].machines.machines`. */
export type MachineRow = {
  id: string;
  name: string;
  stage: MachineStage;
  size: { cpu: number; memoryMb: number; diskMb: number };
  /** Folders on the machine its chats ran in, newest first: Add project's "Folder on a Cloud machine". */
  folders: string[];
  /** When the control plane deletes it (`ttlAt`, epoch ms), for a machine with a time to live. */
  evictAt?: number;
  /** The title of the chat the machine ran last: what tells one machine from another where its name does not. */
  last?: string;
};

/** `sizes`: the sizes the backend offers this person (`GET /v1/capabilities`), for the page's size menu. */
/** `inference`: the included models as the backend's capabilities say them, so a picker lists them with the machines. */
export type MachineList = { machines: MachineRow[]; sizes?: { id: string; allowed: boolean }[]; inference?: unknown; error?: string };

/** What this file needs of the control plane's client. */
export type MachineClient = {
  machines(): Promise<MachineInfo[]>;
  threads(): Promise<ThreadInfo[]>;
  machineAction(id: string, action: "pause" | "resume" | "delete"): Promise<unknown>;
  call?<T>(method: string, path: string): Promise<T>;
};

const MAX_FOLDERS = 12;

/** A machine's state as a stage of cmux's list; none for a machine that is gone. */
export function stageOf(state: MachineState): MachineStage | undefined {
  switch (state) {
    case "ready":
    case "busy":
      return "ready";
    // A machine on its way down reads Paused: a pick wakes it, as it wakes a paused one.
    case "pausing":
    case "paused":
      return "paused";
    case "resuming":
      return "requesting";
    case "creating":
      return "creating";
    case "booting":
      return "booting";
    case "error":
      return "failed";
    case "deleted":
      return undefined;
  }
}

/** The rows of the person's own machines: never a pooled spare, never a deleted one. */
export function machineRows(machines: MachineInfo[], threads: ThreadInfo[]): MachineRow[] {
  const rows: MachineRow[] = [];
  for (const m of machines) {
    const stage = stageOf(m.state);
    if (!stage || m.pooled) continue;
    const size = SIZES[m.size];
    const folders: string[] = [];
    let last: string | undefined;
    for (const t of [...threads].sort((a, b) => b.createdAt - a.createdAt)) {
      if (t.machineId !== m.id) continue;
      last ??= t.title?.trim().slice(0, 80) || undefined;
      const cwd = t.cwd;
      // A chat's own fresh folder (no folder was picked) is no folder to start another chat in.
      if (!cwd || t.cwdOwn || !cwd.startsWith("/") || folders.includes(cwd) || folders.length >= MAX_FOLDERS) continue;
      folders.push(cwd);
    }
    rows.push({
      id: m.id,
      name: m.name,
      stage,
      size: size ? { cpu: size.vcpu, memoryMb: size.memGiB * 1024, diskMb: size.diskGiB * 1024 } : { cpu: 0, memoryMb: 0, diskMb: 0 },
      folders,
      ...(m.ttlAt ? { evictAt: m.ttlAt } : {}),
      ...(last ? { last } : {}),
    });
  }
  return rows;
}

/** The list as it is now. A failed read is an empty list that says why. */
export async function machineList(client: MachineClient): Promise<MachineList> {
  try {
    const [machines, threads, caps] = await Promise.all([
      client.machines(),
      client.threads().catch(() => [] as ThreadInfo[]),
      // Which sizes the plan includes, as the backend says it; a backend that does not say leaves the menu as it was.
      client.call ? client.call<{ sizes?: { id: string; allowed: boolean }[]; inference?: unknown }>("GET", "/v1/capabilities").catch(() => undefined) : undefined,
    ]);
    const sizes = Array.isArray(caps?.sizes) ? caps.sizes.map((x) => ({ id: x.id, allowed: x.allowed === true })) : undefined;
    return { machines: machineRows(machines, threads), ...(sizes ? { sizes } : {}), ...(caps?.inference && typeof caps.inference === "object" ? { inference: caps.inference } : {}) };
  } catch (e) {
    return { machines: [], error: (e as Error).message };
  }
}

/**
 * `cloud_machines <value>`: `list`, or `resume:<id>`, `pause:<id>`, `delete:<id>`. The action is asked of the
 * control plane and the list read after it, so the answer shows the machine's new stage. Throws what the
 * control plane refused.
 */
export async function machinesAsk(client: MachineClient, value: string): Promise<MachineList> {
  const m = /^(resume|pause|delete):([\w.-]+)$/.exec(value.trim());
  if (m) await client.machineAction(m[2]!, m[1] as "resume" | "pause" | "delete");
  else if (value.trim() !== "list") throw new Error(`cloud_machines takes list, resume:<id>, pause:<id> or delete:<id>, not ${value.slice(0, 80)}`);
  return machineList(client);
}

/** `cloud_machine <id>[:/folder]`: the machine a chat starts on, and the folder there it starts in. */
export function machinePick(value: string): { machineId: string; machineCwd?: string } | undefined {
  if (!value.trim()) return undefined;
  const m = /^([\w.-]+)(?::(\/.*))?$/.exec(value.trim());
  if (!m) throw new Error(`cloud_machine takes a machine id, or id:/folder, not ${value.slice(0, 80)}`);
  return { machineId: m[1]!, ...(m[2] ? { machineCwd: m[2] } : {}) };
}

/** Before a start on a picked machine: a paused one is woken, so the thread's start does not wait on a sleeper. */
export async function wakeForStart(client: MachineClient, machineId: string, log: (line: string) => void): Promise<void> {
  const machine = (await client.machines().catch(() => [])).find((x) => x.id === machineId);
  if (!machine) throw new Error("That Cloud machine is gone. Pick another, or start on a new one.");
  if (machine.state !== "paused" && machine.state !== "pausing") return;
  log(`machine ${machineId}: paused, resuming for the start`);
  await client.machineAction(machineId, "resume");
}
