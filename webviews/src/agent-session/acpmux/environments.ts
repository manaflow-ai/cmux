import { readPeerLinkDetail, type PeerLinkDetail } from "./linkState";
import { intl } from "../../ui/intl";
import type { MachineAutoCloud } from "./machineResources";

/// Where a chat runs, as EnvironmentPicker.tsx lists it: this computer, an SSH machine (an `ssh://`
/// acpmux peer) or a Cloud machine (any other peer, or a Cloud chat's host). Machines come from the
/// composer's computers (ComposerContext availableComputers); nothing here keeps its own list.
export type EnvironmentKind = "local" | "ssh" | "cloud";
/// `connected`: acpmux's last word on an SSH or Cloud machine; absent if it said nothing.
/// `state`: acpmux's link state (`connecting`, `connected`, `degraded`, `reconnecting`, `offline`;
/// peer_link.rs `PeerState`), absent from an older daemon or relay; or `paused`/`resuming` for a
/// Cloud machine with no acpmux link that the account says sleeps (cloudMachines.ts `withCloudSleep`).
/// `loadWarning`: a ready machine's load warning (machineResources.ts), as the composer words it.
export type Environment = {
  id: string;
  label: string;
  kind: EnvironmentKind;
  connected?: boolean;
  state?: string;
  loadWarning?: string;
  /// When the link left `connected` (`PeerLinkDetail.since`, epoch ms); absent from an older daemon.
  downSince?: number;
  /// Owner enrolled it in AutoCloud (RFD 0172): its Mac tier, listed after this Mac.
  autoCloud?: MachineAutoCloud;
  /// What the peer is for (`_acpmux/status` `peers[].group`, one parent agent session per VM, #54094):
  /// `own` is the person's, listed inline in a new chat's picker; `agent` sits behind the Agent machines
  /// list. Absent from an older daemon: the name decides (environmentSections).
  group?: PeerGroup;
};

/// A peer's group as acpmux says it (`peers[].group`).
export type PeerGroup = "own" | "agent";

/// The location row's connect choices and the app action each runs (the agent pane allows exactly
/// these; AgentPaneModel.connectActions): SSH… connects a machine, New Cloud Machine creates one on
/// the plan's default size, Sign in for Cloud only signs in, Open Cloud… opens the Cloud page (its
/// storefront lists sizes; the pane knows no plan), Connect Phone… opens Mobile Pairing, Add Machine…
/// opens the Add Device card (tailnet or ~/.ssh/config computer, or a new Cloud VM). A started chat's
/// picker offers one move: Move to Cloud on this Mac, Bring Back Local on a Cloud machine.
export const CONNECT_ACTIONS = {
  ssh: "remote.connect",
  cloud: "newCloudMachine",
  cloudSignIn: "palette.auth.signIn",
  cloudPage: "palette.openCloudPane",
  addMachine: "device.add",
  move: "cloudMove",
  bringBack: "cloudBringBack",
  phone: "palette.mobileConnect",
} as const;
export type ConnectKind = keyof typeof CONNECT_ACTIONS;
/// A started chat's move: to a Cloud machine, or back to this Mac.
export type OffloadKind = Extract<ConnectKind, "move" | "bringBack">;
/// Why each offered move would refuse now, as the chat's right-click menu row says it.
export type OffloadReasons = Readonly<Partial<Record<OffloadKind, string>>>;

/// The `pane.tabState` `moveReasons` (by action id) for the offered `kinds`.
export function offloadReasonsOf(
  kinds: readonly OffloadKind[],
  reasons: Readonly<Record<string, string>>,
): OffloadReasons {
  const out: Partial<Record<OffloadKind, string>> = {};
  for (const kind of kinds) {
    const reason = reasons[CONNECT_ACTIONS[kind]];
    if (reason) out[kind] = reason;
  }
  return out;
}

/// Each peer's kind from `_acpmux/status`: hub-discovered peers carry `where` (`"device"` for the
/// person's own Mac/computer, `"cloud"` for a Cloud machine) with no URL; direct peers fall back to
/// `transport` (`ssh` for `ssh://`, `cloud` for `ws://`/`wss://`) or the raw `url` when talking to
/// acpmux directly.
export function peerKindsFromStatus(status: unknown): Record<string, "ssh" | "cloud"> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const kinds: Record<string, "ssh" | "cloud"> = {};
  for (const peer of peers) {
    const name = (peer as { name?: unknown } | null)?.name;
    if (typeof name !== "string" || !name) continue;
    const { transport, url, where } = peer as { transport?: unknown; url?: unknown; where?: unknown };
    if (where === "device") {
      kinds[name] = "ssh";
      continue;
    }
    if (where === "cloud") {
      kinds[name] = "cloud";
      continue;
    }
    const ssh =
      typeof transport === "string" ? transport === "ssh" : typeof url === "string" && url.startsWith("ssh://");
    kinds[name] = ssh ? "ssh" : "cloud";
  }
  return kinds;
}

/// Each peer's group from `_acpmux/status` (`peers[].group`, #54094): `own` or `agent`. A missing or
/// unknown group is left out, so the name decides (environmentSections).
export function peerGroupsFromStatus(status: unknown): Record<string, PeerGroup> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const groups: Record<string, PeerGroup> = {};
  for (const peer of peers) {
    const { name, group } = (peer ?? {}) as { name?: unknown; group?: unknown };
    if (typeof name === "string" && name && (group === "own" || group === "agent")) groups[name] = group;
  }
  return groups;
}

/// Each peer's `connected` flag from `_acpmux/status` (the relay keeps a JSON boolean;
/// AcpmuxPaneMethods.replyShapes). A missing or non-boolean flag is left out.
export function peerConnectedFromStatus(status: unknown): Record<string, boolean> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const connected: Record<string, boolean> = {};
  for (const peer of peers) {
    const { name, connected: flag } = (peer ?? {}) as { name?: unknown; connected?: unknown };
    if (typeof name === "string" && name && typeof flag === "boolean") connected[name] = flag;
  }
  return connected;
}

/// The registry of each Cloud VM's current peer lease, as this Mac's daemon reports.
export function peerCloudRegistriesFromStatus(status: unknown): Record<string, string> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const registries: Record<string, string> = {};
  for (let i = 0; i < peers.length; i++) {
    const peer = peers[i] as { name?: unknown; cloudRegistryId?: unknown } | null | undefined;
    if (!peer) continue;
    const { name, cloudRegistryId } = peer;
    if (typeof name === "string" && name && typeof cloudRegistryId === "string" && cloudRegistryId)
      registries[name] = cloudRegistryId;
  }
  return registries;
}

/// Each connected peer's `agentLogin` flag from `_acpmux/status` (`agent_login` listed at its last
/// handshake). acpmux forgets features when a link ends, so a disconnected peer reads false: it is
/// left out, like one with no flag (older acpmux), and its chats keep the page's answer until it reads connected.
export function peerAgentLoginFromStatus(status: unknown): Record<string, boolean> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const login: Record<string, boolean> = {};
  for (const peer of peers) {
    const { name, connected, agentLogin } = (peer ?? {}) as {
      name?: unknown;
      connected?: unknown;
      agentLogin?: unknown;
    };
    if (typeof name === "string" && name && connected === true && typeof agentLogin === "boolean")
      login[name] = agentLogin;
  }
  return login;
}

/// Each peer's whole link state from `_acpmux/status` or `_acpmux/peers` rows (`link`, linkState.ts),
/// from a daemon that sends it.
export function peerLinksFromStatus(status: unknown): Record<string, PeerLinkDetail> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const links: Record<string, PeerLinkDetail> = {};
  for (const peer of peers) {
    const row = (peer ?? {}) as { name?: unknown; link?: unknown };
    const detail = row.link === undefined ? undefined : readPeerLinkDetail(row);
    if (typeof row.name === "string" && row.name && detail) links[row.name] = detail;
  }
  return links;
}

export function peerStatesFromStatus(status: unknown): Record<string, string> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const states: Record<string, string> = {};
  for (const peer of peers) {
    const { name, state } = (peer ?? {}) as { name?: unknown; state?: unknown };
    if (typeof name === "string" && name && typeof state === "string" && state) states[name] = state;
  }
  return states;
}

/// Whether a chat can start on the machine now: this Mac always; a peer once its link is `connected`
/// (`degraded` has not finished its handshake) or `idle` (closed while unused; the start connects it,
/// `peer_demand.rs`), or, with no state from the daemon, while not marked disconnected. A Cloud chat's
/// host acpmux does not list counts.
export function environmentReady(environment: Environment): boolean {
  if (environment.kind === "local") return true;
  if (environment.state !== undefined) return environment.state === "connected" || environment.state === "idle";
  return environment.connected !== false;
}

/// Link states of a machine acpmux cannot reach: redialing, down, refused or too old. Connecting and
/// degraded are on their way up; paused and resuming are a sleeping Cloud machine.
const UNREACHABLE_STATES: ReadonlySet<string> = new Set([
  "reconnecting",
  "restarting",
  "offline",
  "authFailed",
  "updateRequired",
]);
/// How long a machine stays unreachable before moving under Unavailable, so a link that drops and
/// returns keeps its row.
export const UNAVAILABLE_AFTER_MS = 5 * 60_000;

/// Whether the list puts the machine under the collapsed Unavailable group (Leo, 2026-11-09, of four
/// retired lanes listed "Reconnecting" for good: "drop retired and unreachable machines from the list,
/// or group them at the bottom"). acpmux has no retired flag, so retired means unreachable: a peer down
/// or redialing for UNAVAILABLE_AFTER_MS (`downSince`; no time from an older daemon counts at once), or a
/// machine only an old chat names. Machines on their way up, sleeping Cloud machines and this Mac never are.
export function environmentUnavailable(environment: Environment, now: number): boolean {
  if (environment.kind === "local" || environmentReady(environment)) return false;
  if (environment.state === undefined) return environment.connected === false;
  if (!UNREACHABLE_STATES.has(environment.state)) return false;
  return environment.downSince === undefined || now - environment.downSince >= UNAVAILABLE_AFTER_MS;
}

/// Link states of a machine acpmux is still dialing: first attempt, unfinished handshake, redial, restart.
const ON_ITS_WAY_STATES: ReadonlySet<string> = new Set(["connecting", "degraded", "reconnecting", "restarting"]);

/// Whether the machine is a pick and reads as live: ready, or dialing and not long down
/// (`environmentUnavailable`). Leo, 2026-11-24: "all the connecting... indicators and the graying out
/// of workspaces, nah let's not do that. let's just keep optimistically connecting and reinforcing the
/// connection". Such a machine is never greyed or labelled Connecting/Reconnecting, and a chat picked
/// on it waits for its link (prompt queue `hostWaitMs`), like the Mac's picker (`Destination.opens`,
/// cmux#55058). Offline, refused sign-in, update and long drop still say so.
export function environmentPickable(environment: Environment, now: number = Date.now()): boolean {
  if (environmentReady(environment)) return true;
  if (environment.state === undefined || !ON_ITS_WAY_STATES.has(environment.state)) return false;
  return !environmentUnavailable(environment, now);
}

/// The name the picker's This Mac row shows: the host's `localMachineName`. Its `machineName` names a
/// seeded chat's machine, so an older host's `machineName` counts only when it is not the chat's machine.
/// A Cloud machine's name never titles This Mac (Leo, 2026-10-30: "the ui is so bad in general for this tho").
export function thisMacName(
  localMachineName: string | undefined,
  machineName: string | undefined,
  chat?: { peer?: string; hostKind?: string; host?: string },
): string | undefined {
  if (localMachineName) return localMachineName;
  if (!machineName) return undefined;
  const chatMachine = chat?.peer || (chat?.hostKind === "cloud" ? chat.host : undefined);
  return machineName === chatMachine ? undefined : machineName;
}

/// The picker's sections: this Mac; the person's machines; Cloud machines and VM pools. acpmux has no
/// peer label, so a pool is read from names: a `ws://`/`wss://` peer or a Cloud chat's host, and any
/// three or more SSH peers named as a shared stem plus number (`gcp-codex-lane-1`, `-2`, `-3`). Other
/// SSH peers are the person's (`big-red`, `cmux16`, a pair like `build-mini-1`/`-2`). An SSH machine
/// enrolled in AutoCloud (RFD 0172) is its Mac tier, listed right after this Mac, in AutoCloud's order.
export type EnvironmentSection = "local" | "autocloud" | "mine" | "fleet";
const POOL_NAME = /^(.*\D)[-_.]?\d+$/;
const POOL_MIN = 3;

function poolStemOf(label: string): string | undefined {
  const len = label.length;
  let end = len;
  while (end > 0) {
    const c = label.charCodeAt(end - 1);
    if (c < 48 || c > 57) break;
    end -= 1;
  }
  if (end === len || end === 0) return undefined;
  for (let i = 0; i < end - 1; i++) {
    const c = label.charCodeAt(i);
    if (c === 10 || c === 13 || c === 0x2028 || c === 0x2029) {
      return POOL_NAME.exec(label)?.[1]?.replace(/[-_.]$/, "");
    }
  }
  const last = label.charCodeAt(end - 1);
  if (last === 45 || last === 95 || last === 46) return label.slice(0, end - 1);
  return label.slice(0, end);
}

function collectPoolStems(environments: readonly Environment[]): {
  stems: Map<string, number> | undefined;
  byIndex: (string | undefined)[];
} {
  let stems: Map<string, number> | undefined;
  const byIndex: (string | undefined)[] = [];
  for (let i = 0; i < environments.length; i++) {
    const env = environments[i]!;
    if (env.kind === "ssh") {
      const stem = poolStemOf(env.label);
      byIndex.push(stem);
      if (stem) {
        stems ??= new Map<string, number>();
        stems.set(stem, (stems.get(stem) ?? 0) + 1);
      }
    } else {
      byIndex.push(undefined);
    }
  }
  return { stems, byIndex };
}

function classifySection(
  environment: Environment,
  stem: string | undefined,
  stems: Map<string, number> | undefined,
): EnvironmentSection {
  if (environment.kind === "local") return "local";
  if (environment.kind === "cloud") return "fleet";
  if (environment.autoCloud) return "autocloud";
  // acpmux's own word beats the name: `agent` is the fleet's, `own` the person's.
  if (environment.group === "agent") return "fleet";
  if (environment.group === "own") return "mine";
  return stem && stems !== undefined && (stems.get(stem) ?? 0) >= POOL_MIN ? "fleet" : "mine";
}

export function environmentSections(environments: readonly Environment[]): Map<string, EnvironmentSection> {
  const { stems, byIndex } = collectPoolStems(environments);
  const sections = new Map<string, EnvironmentSection>();
  for (let i = 0; i < environments.length; i++) {
    const environment = environments[i]!;
    sections.set(environment.id, classifySection(environment, byIndex[i], stems));
  }
  return sections;
}

// Made on first ordering, not while the pane's modules evaluate ahead of its handshake.
let collator: Intl.Collator | undefined;
const byName = () => (collator ??= intl.Collator(undefined, { numeric: true, sensitivity: "base" }));

function sortBucketByLabel<T extends Environment>(bucket: T[]): void {
  if (bucket.length <= 1) return;
  const names = byName();
  bucket.sort((a, b) => names.compare(a.label, b.label));
}

/// The picker's order: This Mac, the person's machines, then Cloud and VMs; within each, startable
/// machines first, then connecting or down ones, each by name with numbers in order (`lane-2` before `lane-10`).
export function orderEnvironments<T extends Environment>(environments: readonly T[]): T[] {
  const len = environments.length;
  if (len <= 1) return len === 0 ? [] : [environments[0]!];
  const { stems, byIndex } = collectPoolStems(environments);
  const localReady: T[] = [];
  const localOther: T[] = [];
  const autoReady: T[] = [];
  const autoOther: T[] = [];
  const mineReady: T[] = [];
  const mineOther: T[] = [];
  const fleetReady: T[] = [];
  const fleetOther: T[] = [];
  for (let i = 0; i < len; i++) {
    const environment = environments[i]!;
    const section = classifySection(environment, byIndex[i], stems);
    const ready = environmentReady(environment);
    if (section === "local") (ready ? localReady : localOther).push(environment);
    else if (section === "autocloud") (ready ? autoReady : autoOther).push(environment);
    else if (section === "mine") (ready ? mineReady : mineOther).push(environment);
    else (ready ? fleetReady : fleetOther).push(environment);
  }
  sortBucketByLabel(localReady);
  sortBucketByLabel(localOther);
  sortBucketByLabel(autoReady);
  sortBucketByLabel(autoOther);
  sortBucketByLabel(mineReady);
  sortBucketByLabel(mineOther);
  sortBucketByLabel(fleetReady);
  sortBucketByLabel(fleetOther);
  const out: T[] = [];
  for (let i = 0; i < localReady.length; i++) out.push(localReady[i]!);
  for (let i = 0; i < localOther.length; i++) out.push(localOther[i]!);
  for (let i = 0; i < autoReady.length; i++) out.push(autoReady[i]!);
  for (let i = 0; i < autoOther.length; i++) out.push(autoOther[i]!);
  for (let i = 0; i < mineReady.length; i++) out.push(mineReady[i]!);
  for (let i = 0; i < mineOther.length; i++) out.push(mineOther[i]!);
  for (let i = 0; i < fleetReady.length; i++) out.push(fleetReady[i]!);
  for (let i = 0; i < fleetOther.length; i++) out.push(fleetOther[i]!);
  return out;
}

/// The machines ⌥⌘1–9 number: the listed ones a chat can start on.
export function numberedEnvironments(environments: readonly Environment[]): Environment[] {
  const len = environments.length;
  if (len === 0) return [];
  const { stems, byIndex } = collectPoolStems(environments);
  const localReady: Environment[] = [];
  const autoReady: Environment[] = [];
  const mineReady: Environment[] = [];
  const fleetReady: Environment[] = [];
  for (let i = 0; i < len; i++) {
    const environment = environments[i]!;
    if (!environmentReady(environment)) continue;
    const section = classifySection(environment, byIndex[i], stems);
    if (section === "local") localReady.push(environment);
    else if (section === "autocloud") autoReady.push(environment);
    else if (section === "mine") mineReady.push(environment);
    else fleetReady.push(environment);
  }
  const out: Environment[] = [];
  const buckets = [localReady, autoReady, mineReady, fleetReady];
  for (let b = 0; b < buckets.length && out.length < 9; b++) {
    const bucket = buckets[b]!;
    if (bucket.length === 0) continue;
    sortBucketByLabel(bucket);
    const take = Math.min(bucket.length, 9 - out.length);
    for (let i = 0; i < take; i++) out.push(bucket[i]!);
  }
  return out;
}

/// The environment ⌥⌘`digit` picks. The digit counts the full list, never a filtered one, so a
/// shortcut names the same machine whatever the search holds.
export function environmentForDigit(environments: readonly Environment[], digit: number): Environment | undefined {
  if (!Number.isInteger(digit) || digit < 1 || digit > 9) return undefined;
  return numberedEnvironments(environments)[digit - 1];
}

/// The digit of an ⌥⌘1–9 key event, from its physical key (Option changes `key` on a Mac).
export function environmentDigit(
  event: Pick<KeyboardEvent, "altKey" | "metaKey" | "ctrlKey" | "shiftKey" | "code">,
): number | undefined {
  if (!event.altKey || !event.metaKey || event.ctrlKey || event.shiftKey) return undefined;
  const code = event.code;
  if (code.length === 6 && code.startsWith("Digit")) {
    const digit = code.charCodeAt(5) - 48;
    if (digit >= 1 && digit <= 9) return digit;
  }
  return undefined;
}

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// A saved environment as the page edits it (New Tab page, preview): a name for where a chat starts.
/// This computer or an SSH machine (acpmux peer), a folder, and on this computer an optional new git
/// worktree per chat. The host keeps them (`environment.list`/`save`/`remove`;
/// AgentPaneEnvironmentRequest.swift). No id before first save.
export type SavedEnvironmentDraft = {
  id?: string;
  name: string;
  kind: "local" | "ssh";
  /// Kind `ssh`: the peer's name.
  host?: string;
  folder?: string;
  /// Kind `local` with a folder: each chat starts in a new worktree of it.
  worktree?: boolean;
};

/// A saved environment: the host assigned its id and time.
export type SavedEnvironment = SavedEnvironmentDraft & { id: string; updatedAt: number };

/// A saved environment that is only a local folder (no worktree): a place, not a machine. The picker
/// lists it with the folders, never among machines (Leo, 2026-11-03, on Claude Desktop listing such a
/// folder as an environment: "imo claude has kinda s***ty ways to deal with remote stuff. chatgpt's is better.").
export function savedEnvironmentIsFolder(environment: SavedEnvironmentDraft): boolean {
  return environment.kind === "local" && Boolean(environment.folder) && !environment.worktree;
}

/// A saved environment's picker name: an SSH one adds its machine unless the name already does. One
/// named just after its machine adds its folder ("cmux16 · Projects"), so it never reads as the
/// machine's own row (Claude Desktop listed "cmux16" twice).
export function savedEnvironmentLabel(environment: SavedEnvironmentDraft): string {
  const host = environment.kind === "ssh" ? environment.host : undefined;
  if (!host) return environment.name;
  const name = environment.name.toLowerCase();
  const hostLower = host.toLowerCase();
  if (name === hostLower) {
    const rawFolder = environment.folder;
    if (rawFolder) {
      let end = rawFolder.length;
      while (end > 0 && rawFolder.charCodeAt(end - 1) === 47) end -= 1;
      if (end > 0) {
        const slash = rawFolder.lastIndexOf("/", end - 1);
        const folder = rawFolder.slice(slash + 1, end);
        if (folder) return `${environment.name} · ${folder}`;
      }
    }
    return environment.name;
  }
  if (name.includes(hostLower)) return environment.name;
  return `${environment.name} · ${host}`;
}

export type SavedEnvironmentHost = {
  list(): Promise<SavedEnvironment[]>;
  save(environment: SavedEnvironmentDraft): Promise<SavedEnvironment>;
  remove(id: string): Promise<void>;
};

/// The host's caps (AgentPaneEnvironment.swift).
export const SAVED_ENVIRONMENT_NAME_LIMIT = 80;

export function savedEnvironmentHost(callNative: Native): SavedEnvironmentHost {
  return {
    list: () =>
      callNative("environment.list", {}).then((reply) =>
        ((reply as { environments?: unknown[] } | undefined)?.environments ?? []).filter(isSavedEnvironment),
      ),
    save: (environment) =>
      callNative("environment.save", { environment }).then((reply) => {
        const saved = (reply as { environment?: unknown } | undefined)?.environment;
        if (!isSavedEnvironment(saved)) throw new Error("environment.save");
        return saved;
      }),
    remove: (id) => callNative("environment.remove", { id }).then(() => undefined),
  };
}

function isSavedEnvironment(value: unknown): value is SavedEnvironment {
  const environment = value as Partial<SavedEnvironment> | null;
  return (
    typeof environment?.id === "string" &&
    typeof environment.name === "string" &&
    (environment.kind === "local" || environment.kind === "ssh") &&
    typeof environment.updatedAt === "number"
  );
}

/// What the host gets for a draft: name trimmed, blank folder dropped, only the fields the kind uses.
export function savedEnvironmentToSave(draft: SavedEnvironmentDraft): SavedEnvironmentDraft {
  const folder = draft.folder?.trim();
  return {
    ...(draft.id ? { id: draft.id } : {}),
    name: draft.name.trim(),
    kind: draft.kind,
    ...(draft.kind === "ssh" && draft.host ? { host: draft.host } : {}),
    ...(folder ? { folder } : {}),
    ...(draft.kind === "local" && folder && draft.worktree ? { worktree: true } : {}),
  };
}

/// Whether a draft can be saved: name within the cap, a host for SSH, and a folder the host takes
/// (absolute, or from home).
export function savedEnvironmentReady(draft: SavedEnvironmentDraft): boolean {
  const name = draft.name.trim();
  if (!name || name.length > SAVED_ENVIRONMENT_NAME_LIMIT) return false;
  if (draft.kind === "ssh" && !draft.host) return false;
  const folder = draft.folder?.trim();
  if (!folder) return true;
  const c0 = folder.charCodeAt(0);
  return c0 === 47 || (c0 === 126 && (folder.length === 1 || folder.charCodeAt(1) === 47));
}

/// The list after a save: the saved one first (host sorts by `updatedAt`), replacing itself.
export function withSavedEnvironment(list: readonly SavedEnvironment[], saved: SavedEnvironment): SavedEnvironment[] {
  const out: SavedEnvironment[] = [saved];
  for (let i = 0; i < list.length; i++) {
    const environment = list[i]!;
    if (environment.id !== saved.id) out.push(environment);
  }
  return out;
}

type Host = { peer?: string | undefined; host?: string | undefined; hostKind?: string | undefined };

/// The machines besides this one: acpmux's peers, then hosts its chats ran on (a chat's peer, else a
/// Cloud chat's host), then `extra`, each once, never `local`. `peerKinds` transport sets the kind:
/// `ssh://` is SSH; any other, or an unlisted Cloud chat host, is Cloud. A peer carries acpmux's last
/// connection word (`peerConnected`) and link state (`peerStates`); a Cloud chat's host neither. A
/// chat's peer acpmux no longer lists is not connected: listed, no pick. Used by the composer's
/// computers and the New Tab machines widget.
export function knownMachines(
  peers: readonly string[],
  chats: readonly Host[],
  peerKinds: Record<string, "ssh" | "cloud">,
  extra: readonly Host[] = [],
  peerConnected: Record<string, boolean> = {},
  peerStates: Record<string, string> = {},
): Environment[] {
  const machines: Environment[] = [];
  const seen = new Set<string>();
  const hasChatsOrExtra = chats.length > 0 || extra.length > 0;
  const listedPeers = hasChatsOrExtra ? new Set<string>(peers) : undefined;
  const add = (id: string, label: string, cloudHost: boolean, knownListed: boolean) => {
    if (id === "local" || seen.has(id)) return;
    seen.add(id);
    const listed = knownListed || cloudHost || listedPeers!.has(id);
    const connected = cloudHost ? undefined : listed ? peerConnected[id] : false;
    const state = cloudHost || !listed ? undefined : peerStates[id];
    const entry: Environment = {
      id,
      label,
      kind: !cloudHost && peerKinds[id] === "ssh" ? "ssh" : "cloud",
    };
    if (connected !== undefined) entry.connected = connected;
    if (state !== undefined) entry.state = state;
    machines.push(entry);
  };
  for (let i = 0; i < peers.length; i++) {
    const peer = peers[i]!;
    add(peer, peer, false, true);
  }
  for (let i = 0; i < chats.length; i++) {
    const chat = chats[i]!;
    const peer = chat.peer ?? (chat.hostKind === "cloud" ? chat.host : undefined);
    if (peer) add(peer, chat.host ?? peer, !chat.peer, false);
  }
  for (let i = 0; i < extra.length; i++) {
    const chat = extra[i]!;
    const peer = chat.peer ?? (chat.hostKind === "cloud" ? chat.host : undefined);
    if (peer) add(peer, chat.host ?? peer, !chat.peer, false);
  }
  if (machines.length <= 1) return machines;
  // One name, one row: an unlisted chat peer is labelled by its host, which may equal a listed
  // machine's name. That row then adds its peer ("cmux16 (cmux16-tailnet)"), so no two rows read alike.
  const named = new Map<string, number>();
  const lowered: string[] = [];
  let hasDuplicate = false;
  for (let i = 0; i < machines.length; i++) {
    const key = machines[i]!.label.toLowerCase();
    lowered.push(key);
    const count = (named.get(key) ?? 0) + 1;
    named.set(key, count);
    if (count > 1) hasDuplicate = true;
  }
  if (!hasDuplicate) return machines;
  for (let i = 0; i < machines.length; i++) {
    const machine = machines[i]!;
    if ((named.get(lowered[i]!) ?? 0) > 1 && machine.label !== machine.id) {
      machines[i] = { ...machine, label: `${machine.label} (${machine.id})` };
    }
  }
  return machines;
}
