/// Cloud v2 behind the composer's machine list (cloudMachines.ts): the person's Cloud v2 machines as the rows the
/// list already draws, the menu's Resume, Pause and Delete, a new chat on a picked machine, and Add project's
/// "Folder on a Cloud machine".
///
/// A Cloud v2 machine is no acpmux peer: a chat on it runs through the bridge on this computer
/// (cloud-ts/apps/cmux-bridge), so the app's own `cloudMachine.*` calls know nothing of it. With Cloud v2 on they
/// are answered from the bridge instead (machines.ts there), in the calls' own shapes:
///   cloudMachine.list     the bridge's rows as `machines`, signed in and loaded; the app's own answer keeps the
///                         account, team and plan it carries
///   cloudMachine.resume   `cloud_machines resume:<id>`, `.pause` and `.delete` alike (Delete asks first)
///   cloudMachine.open, .wakeHint, .prewarm    nothing to do for a v2 machine: answered at once
/// The list is what the bridge tells a chat in no folder unasked (as the repository picker is read,
/// cloudV2GitHub.ts): opening a menu has no press to spend on an ask. An action is a press, and asks.
/// Off (no `cloud-v2` harness), every call goes to the app as before.
import { CLOUD_SIZES } from "./cloudPlans";
import { cloudV2ListSignedIn } from "./cloudV2";
import { isCloudChatFolder, isCloudMirrorFolder } from "./folderlessCloud";
import type { CloudFolder } from "./sourcePickerModel";
import { releaseFlagOn } from "../../experiments/releaseFlags";

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// One machine as the bridge lists it (`_meta["cmux.cloud"].machines.machines`).
export type CloudV2MachineRow = {
  id: string;
  name: string;
  stage: string;
  size?: { cpu?: number; memoryMb?: number; diskMb?: number };
  folders: string[];
  /// The title of the chat the machine ran last.
  last?: string;
};

export type CloudV2MachinesPort = {
  /// Cloud v2 is on (`cloudV2On` of the catalog drawn now).
  on(): boolean;
  /// A chat of the bridge nobody sees, in no folder: `heard` gets each `_meta` the bridge says of it until it
  /// answers true (direct.ts `cloudV2Told`).
  told(heard: (meta: unknown) => boolean): Promise<void>;
  /// Asks the bridge `cloud_machines <value>` with the press at hand; its whole answer.
  ask(value: string): Promise<unknown>;
  /// Asks the person before a machine is deleted; true to go on.
  confirmDelete(machine: CloudV2MachineRow): boolean | Promise<boolean>;
};

/// How long one read serves: a menu's open and the reads right after it are one ask of the bridge.
export const CLOUD_V2_MACHINES_FRESH_MS = 20_000;
/// How long after a read that heard nothing the next is held back: each read starts and ends a chat of the bridge
/// and waits for its word, and a bridge that says nothing (an older one) would hold every list read that long.
export const CLOUD_V2_MACHINES_RETRY_MS = 60_000;
/// The waits before a read that could not ask at all is tried again: a page's first read comes before its
/// connection to acpmux is up, and the bridge was never asked. Such a read is no silence of the bridge's, so it
/// never holds the next reads back for CLOUD_V2_MACHINES_RETRY_MS (a fresh New Tab then showed the current
/// Cloud's list and plan for a minute: every size pickable, "None yet" under Folder on a Cloud machine).
export const CLOUD_V2_MACHINES_UNASKED_MS = [300, 600, 1200, 2400];

/// The rows of a bridge answer or update (`_meta`), undefined when it carries no list.
export function cloudV2MachineRows(meta: unknown): CloudV2MachineRow[] | undefined {
  const cloud = (meta as Record<string, unknown> | null | undefined)?.["cmux.cloud"];
  const list = (cloud as { machines?: { machines?: unknown } } | undefined)?.machines?.machines;
  if (!Array.isArray(list)) return undefined;
  // cmux Cloud off by release flag: the bridge's list reads as empty.
  if (!releaseFlagOn("cloudRelease")) return [];
  const rows: CloudV2MachineRow[] = [];
  for (const raw of list) {
    const { id, name, stage, size, folders, last } = (raw ?? {}) as Record<string, unknown>;
    if (typeof id !== "string" || !id || typeof name !== "string" || !name || typeof stage !== "string") continue;
    rows.push({
      id,
      name,
      stage,
      ...(size && typeof size === "object" ? { size: size as CloudV2MachineRow["size"] } : {}),
      folders: Array.isArray(folders)
        ? folders.filter((folder): folder is string => typeof folder === "string" && folder.startsWith("/"))
        : [],
      ...(typeof last === "string" && last.trim() ? { last: last.trim() } : {}),
    });
  }
  return rows;
}

/// The plan as Cloud v2's backend offers sizes to this person (`_meta["cmux.cloud"].machines.sizes`, the control
/// plane's capabilities `{id, allowed}` rows, as the bridge's list carries them), in the shape of the app's
/// `cloudMachine.list` `plan` (cloudPlans.ts `cloudPlanFromReply`): the size menu then locks what this backend
/// refuses, not what the current Cloud's plan says. No size allowed reads as no plan. Undefined when the bridge
/// says no sizes (an older bridge): the app's own plan stays.
export function cloudV2Plan(meta: unknown): { state: "active" | "none"; max_size?: string } | undefined {
  const cloud = (meta as Record<string, unknown> | null | undefined)?.["cmux.cloud"];
  const sizes = (cloud as { machines?: { sizes?: unknown } } | undefined)?.machines?.sizes;
  if (!Array.isArray(sizes) || sizes.length === 0) return undefined;
  const allowed = new Set(
    sizes.flatMap((raw) => {
      const { id, allowed } = (raw ?? {}) as Record<string, unknown>;
      return typeof id === "string" && allowed === true ? [id] : [];
    }),
  );
  // The largest of the ladder (cloudPlans.ts CLOUD_SIZES) the backend allows.
  const largest = [...CLOUD_SIZES].reverse().find((size) => allowed.has(size));
  return largest ? { state: "active", max_size: largest } : { state: "none" };
}

/// Why the bridge could not read the machine list (no account, a refused team), when its answer says so. A list
/// that failed is empty and says nothing of sign-in (cloudV2.ts `cloudV2ListSignedIn`).
export function cloudV2MachinesError(meta: unknown): string | undefined {
  const cloud = (meta as Record<string, unknown> | null | undefined)?.["cmux.cloud"];
  const error = (cloud as { machines?: { error?: unknown } } | undefined)?.machines?.error;
  return typeof error === "string" && error ? error : undefined;
}

/// The machines last read, for what is not a host call: which ids are Cloud v2's, and their folders.
let known: readonly CloudV2MachineRow[] = [];

/// Whether `id` is one of the person's Cloud v2 machines, as last read.
export function isCloudV2Machine(id: string | undefined): boolean {
  return id !== undefined && known.some((machine) => machine.id === id);
}

/// The Cloud v2 machine of id `id`, as last read.
export function cloudV2MachineById(id: string | undefined): CloudV2MachineRow | undefined {
  return id === undefined ? undefined : known.find((machine) => machine.id === id);
}

/// The Cloud v2 machines' folders for the composer: each folder a chat worked in on one, under the machine's row
/// id in the machine list (`rowId`: cloudMachines.ts' `cloud-machine:<id>`), so a pick goes the way a machine's
/// pick does. A machine that failed to start offers none.
///
/// A machine with no such folder (only folderless chats ran there, or folders brought from this Mac, or no chat
/// yet) gets one row for its home, marked `home`: Add project's "Folder on a Cloud machine" lists it, so that list
/// never reads "None yet" beside machines, and the folder menu itself leaves it out (it listed every machine there
/// as "~ /home/cmux", rows that all read the same). `stage`: the machine's state in the machine list's own words
/// (none for one a chat can start on at once); `note`: the chat it ran last.
export function cloudV2MachineFolders(
  rowId: (machineId: string) => string,
  label: (path: string) => string,
  machines: readonly CloudV2MachineRow[] = known,
  stage: (peer: string) => string | undefined = () => undefined,
): CloudFolder[] {
  return machines
    .filter((machine) => machine.stage !== "failed")
    .flatMap((machine) => {
      const peer = rowId(machine.id);
      const said = stage(peer);
      const row = {
        peer,
        machine: machine.name,
        ...(said ? { stage: said } : {}),
        ...(machine.last ? { note: machine.last } : {}),
      };
      const folders = machine.folders.filter(offered);
      if (folders.length === 0) {
        const home = machine.folders.map((path) => MACHINE_HOME.exec(path)?.[1]).find(Boolean);
        return [{ id: home ?? CLOUD_V2_MACHINE_HOME, label: CLOUD_V2_MACHINE_HOME, home: true as const, ...row }];
      }
      return folders.map((path) => ({ id: path, label: label(path), ...row }));
    });
}

/// A machine's home as a folder row's label, and its id when no chat's folder says where home is: a pick of it
/// names the machine alone (`cloudV2PickFolder`), and the chat starts where the machine starts chats.
export const CLOUD_V2_MACHINE_HOME = "~";
const MACHINE_HOME = /^((?:\/home\/[^/]+)|\/root)(?:\/|$)/;

/// The folder a picked row names for the bridge (`cloud_machine <id>:/folder`): an absolute path, else none.
export function cloudV2PickFolder(folder: string | undefined): string | undefined {
  return folder?.startsWith("/") ? folder : undefined;
}

/// A folder on a machine worth offering: never a folderless chat's own fresh folder (`~/chats/<chat>`), nor
/// a folder of this Mac brought for one chat (`~/chats/folders/<id>/<name>`: a projected one is served from this
/// Mac for that chat alone, and the Mac's own folder is the pick for another).
function offered(path: string): boolean {
  return !isCloudChatFolder(path) && !isCloudMirrorFolder(path);
}

/// The machine a new Cloud v2 chat starts on, picked in the machine list, and the folder on it if one was picked.
/// `home`: the machine's own home was picked (Add project's "Folder on a Cloud machine"): the chat starts where
/// the machine starts chats, and nothing of this computer is brought.
export type CloudV2MachinePick = { id: string; name: string; folder?: string; home?: true };

let picked: CloudV2MachinePick | undefined;
const pickListeners = new Set<() => void>();

/// Sets (or, with none, clears) the machine the next Cloud v2 start runs on.
export function setCloudV2MachinePick(next: CloudV2MachinePick | undefined): void {
  if (picked?.id === next?.id && picked?.folder === next?.folder && picked?.home === next?.home) return;
  picked = next;
  for (const listener of pickListeners) listener();
}

export function cloudV2MachinePick(): CloudV2MachinePick | undefined {
  return picked;
}

export function subscribeCloudV2MachinePick(listener: () => void): () => void {
  pickListeners.add(listener);
  return () => pickListeners.delete(listener);
}

/// The bridge's `cloud_machine` value for a pick: the machine, and the folder on it after a colon.
export function cloudV2MachineOption(pick: CloudV2MachinePick): string {
  return pick.folder ? `${pick.id}:${pick.folder}` : pick.id;
}

/// The app's row provider for a Cloud v2 machine (`AgentPaneCloudMachines.Provider.cloudV2`).
export const CLOUD_V2_PROVIDER = "cloud-v2";

/// The bridge's rows, then each machine the app lists that the bridge does not (yet): a Cloud v2 machine New Cloud
/// Machine just made (the bridge's list is read at most every CLOUD_V2_MACHINES_FRESH_MS), as a v2 row with no
/// folders, and a machine of another provider (`provider` other than cloud-v2, a classic Cloud VM) as the app sent
/// it. The bridge's row wins for a machine both list: it knows the machine's folders and last chat. A row with no
/// `provider` (an older app) is left out.
export function withAppRows(
  rows: readonly CloudV2MachineRow[],
  own: unknown,
): (CloudV2MachineRow | Record<string, unknown>)[] {
  const listed = (own as { machines?: unknown } | null | undefined)?.machines;
  const merged: (CloudV2MachineRow | Record<string, unknown>)[] = [...rows];
  if (!Array.isArray(listed)) return merged;
  const ids = new Set(rows.map((row) => row.id));
  for (const raw of listed) {
    const row = (raw ?? {}) as Record<string, unknown>;
    // A row that names no provider is an older app's (the retired Cloud's machines): the bridge's list replaces it.
    if (typeof row.id !== "string" || !row.id || ids.has(row.id) || typeof row.provider !== "string") continue;
    ids.add(row.id);
    if (row.provider !== CLOUD_V2_PROVIDER) {
      merged.push(row);
      continue;
    }
    if (typeof row.name !== "string" || !row.name || typeof row.stage !== "string") continue;
    merged.push({
      id: row.id,
      name: row.name,
      stage: row.stage,
      ...(row.size && typeof row.size === "object" ? { size: row.size as CloudV2MachineRow["size"] } : {}),
      folders: [],
    });
  }
  return merged;
}

/// The app's host for the machine list (`call` of cloudMachines.ts) with Cloud v2 in front. `host` is the app's own.
export function cloudV2MachinesCall(
  port: CloudV2MachinesPort,
  host: Call,
  now: () => number = Date.now,
  wait: (ms: number) => Promise<void> = (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
): Call {
  let last: { at: number; rows: CloudV2MachineRow[] } | undefined;
  let running: Promise<CloudV2MachineRow[] | undefined> | undefined;
  let failed: number | undefined;
  /// The bridge's reason its last list could not be read; a signed-out account must not read as signed in.
  let listError: string | undefined;
  /// The sizes Cloud v2 offers, as a plan (`cloudV2Plan`), from the newest list that said them.
  let plan: ReturnType<typeof cloudV2Plan>;
  const keep = (rows: CloudV2MachineRow[]) => {
    last = { at: now(), rows };
    known = rows;
    return rows;
  };
  // What the bridge tells of the machines; undefined when it said nothing (an older bridge, Cloud v2 unreachable).
  const read = (fresh: boolean): Promise<CloudV2MachineRow[] | undefined> => {
    if (!fresh && last && now() - last.at < CLOUD_V2_MACHINES_FRESH_MS) return Promise.resolve(last.rows);
    if (running) return running;
    if (failed !== undefined && now() - failed < CLOUD_V2_MACHINES_RETRY_MS) return Promise.resolve(last?.rows);
    let heardRows: CloudV2MachineRow[] | undefined;
    const heard = (meta: unknown) => {
      const rows = cloudV2MachineRows(meta);
      if (!rows) return false;
      heardRows = rows;
      listError = cloudV2MachinesError(meta);
      plan = cloudV2Plan(meta) ?? plan;
      return true;
    };
    // True once the bridge was asked (it answered, or said nothing in its time); false when no ask could be made.
    const asked = (): Promise<boolean> =>
      port.told(heard).then(
        () => true,
        () => false,
      );
    const reading = (async () => {
      let reached = await asked();
      for (const ms of CLOUD_V2_MACHINES_UNASKED_MS) {
        if (reached || heardRows) break;
        await wait(ms);
        reached = await asked();
      }
      running = undefined;
      // Only a bridge that was asked and said nothing holds the next reads back.
      failed = heardRows || !reached ? undefined : now();
      return heardRows ? keep(heardRows) : undefined;
    })();
    running = reading;
    return reading;
  };
  const act = async (action: "resume" | "pause" | "delete", id: string) => {
    const rows = cloudV2MachineRows(((await port.ask(`${action}:${id}`)) as { _meta?: unknown } | undefined)?._meta);
    if (rows) keep(rows);
    else last = undefined;
    return {};
  };
  return async (method, params = {}) => {
    if (!port.on()) return host(method, params);
    if (method === "cloudMachine.list") {
      // The app's answer carries the account, its teams and the plan; its machines are the current Cloud's.
      const [rows, own] = await Promise.all([read(params.fresh === true), host(method, params).catch(() => undefined)]);
      if (!rows) {
        if (own === undefined) throw new Error("cloud v2: no machine list"); // l10n-allow: never shown.
        return own;
      }
      const machines = withAppRows(rows, own);
      known = machines.filter((row): row is CloudV2MachineRow => !("provider" in row) || row.provider === CLOUD_V2_PROVIDER);
      return {
        ...(own && typeof own === "object" ? own : {}),
        signedIn: cloudV2ListSignedIn(own, listError),
        // Cloud v2 decides the sizes of a v2 start: its own word replaces the current Cloud's plan.
        ...(plan ? { plan } : {}),
        loaded: true,
        // The app's cmux Cloud classic VMs (`classic: true`) follow, never `known`: no v2 chat runs on one. An app
        // row with a `provider` came through withAppRows; one without is added here. `classicMove` rides `own`.
        machines: [...machines, ...classicMachines(own).filter((row) => !machines.some((m) => m.id === (row as { id?: unknown }).id))],
        lastSeenAt: undefined,
      };
    }
    const id = typeof params.id === "string" ? params.id : undefined;
    if (!isCloudV2Machine(id)) return host(method, params);
    if (method === "cloudMachine.resume") return act("resume", id!);
    if (method === "cloudMachine.pause") return act("pause", id!);
    if (method === "cloudMachine.delete") {
      const machine = cloudV2MachineById(id)!;
      if (!(await port.confirmDelete(machine))) return {};
      return act("delete", id!);
    }
    // A v2 machine has no window of its own to open and no wake to hint: a start on it wakes it (the bridge).
    if (method === "cloudMachine.open" || method === "cloudMachine.wakeHint" || method === "cloudMachine.prewarm")
      return {};
    return host(method, params);
  };
}

/// The app's own `cloudMachine.list` rows that are cmux Cloud classic VMs (`classic: true`), as it sent them. Their ids
/// are never a v2 machine's, so their Resume, Open and Move go to the app (`host`).
function classicMachines(own: unknown): unknown[] {
  const machines = (own as { machines?: unknown } | null | undefined)?.machines;
  return Array.isArray(machines)
    ? machines.filter((machine) => (machine as { classic?: unknown } | null)?.classic === true)
    : [];
}

/// Tests start from nothing read and nothing picked.
export function resetCloudV2MachinesForTest(): void {
  known = [];
  picked = undefined;
}
