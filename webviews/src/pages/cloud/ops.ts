// Wire names and types of the `cmux.cloud` namespace as `cmux-cloud` answers them in the `cmux.wire/1` era
// (plans/cmux-next/cloud-client-contract.md 1.2, 1.3; server `ops/*.rs`, `api/models.rs`).
// Records are snake_case. Ops are the server's `ops/mod.rs` OPS minus those the page skips; client-only
// ops (files, ports, browser) keep camelCase. Mutations carry `idempotency_key` in params
// (react-pages.md); the host moves it to the op request's key.

// Backend records are the catalog's generated types (clients/ts/cloud/src/generated.ts): type-only, so
// no client code ships in the page bundle.
import type * as Wire from "../../../../clients/ts/cloud/src/generated";

/** The catalog's answer of one op. */
type Result<Op extends Wire.CloudOpName> = Wire.CloudOps[Op]["result"];

export const CloudOps = {
  authStatus: "cmux.cloud.auth.status",
  /**
   * Event stream: the app's account changed (sign-in/out, restored session, team switch). The first event is
   * the current account; the page rereads `authStatus` on each. A host without it answers unknown op; the page goes on.
   */
  authWatch: "cmux.cloud.auth.watch",
  machineList: "cmux.cloud.machine.list",
  machineWatch: "cmux.cloud.machine.watch",
  machineCreate: "cmux.cloud.machine.create",
  machineRename: "cmux.cloud.machine.rename",
  machineStart: "cmux.cloud.machine.start",
  machinePause: "cmux.cloud.machine.pause",
  machineResize: "cmux.cloud.machine.resize",
  machineDelete: "cmux.cloud.machine.delete",
  machineIdlePolicySet: "cmux.cloud.machine.idle_policy.set",
  /** Pin a machine against automatic deletion (`keep: false` unpins). */
  machineKeep: "cmux.cloud.machine.keep",
  /** Archive a paused machine's disk (a snapshot with `archive_of`), then delete the machine. */
  machineArchiveDelete: "cmux.cloud.machine.archive_delete",
  /** The team's cleanup numbers (team admin) and the caller's email heads-up. */
  retentionSet: "cmux.cloud.retention.set",
  machineUpgrade: "cmux.cloud.machine.upgrade",
  machineConnect: "cmux.cloud.machine.connect",
  snapshotList: "cmux.cloud.snapshot.list",
  snapshotCreate: "cmux.cloud.snapshot.create",
  snapshotRestore: "cmux.cloud.snapshot.restore",
  snapshotDelete: "cmux.cloud.snapshot.delete",
  planGet: "cmux.cloud.plan.get",
  /**
   * The team's Cloud usage this month and price (cmux-platform metering): awake vCPU/memory seconds, disk held
   * while paused, `usd` per meter and total, uncounted `gaps`, card on file, test-mode payments. The page shows `usd`; it prices nothing.
   */
  usageCurrent: "cmux.cloud.usage.current",
  billingCheckout: "cmux.cloud.billing.checkout",
  /**
   * The host's read of billing (`billing.status`, cmux.com `GET /api/billing/plan`): `{payment_past_due}`,
   * true when the latest renewal failed. Served by the app, not the server; unserved, signed out or failed shows no notice.
   */
  billingStatus: "cmux.cloud.billing.status",
  migrationStatus: "cmux.cloud.migration.status",
  migrationStart: "cmux.cloud.migration.start",
  fsList: "cmux.cloud.fs.list",
  fsStat: "cmux.cloud.fs.stat",
  fsRead: "cmux.cloud.fs.read",
  fsWrite: "cmux.cloud.fs.write",
  fsMkdir: "cmux.cloud.fs.mkdir",
  fsRemove: "cmux.cloud.fs.remove",
  filePush: "cmux.cloud.file.push",
  filePull: "cmux.cloud.file.pull",
  /** Event stream: a file transfer ended (`done`, `failed` or `cancelled`). */
  fileTransferChanged: "cmux.cloud.file.transfer.changed",
  portList: "cmux.cloud.port.list",
  portForward: "cmux.cloud.port.forward",
  portClose: "cmux.cloud.port.close",
  browserOpen: "cmux.cloud.browser.open",
} as const;

/** Native preview actions, separate from server ops so the Cloud app card can reuse the share/revoke flow. */
export const CloudActions = {
  previewShare: "cloudPreviewShare",
  previewRevoke: "cloudPreviewRevoke",
  /** Manage Billing: the app's `billing.openPortal`, opened by `cmux billing portal`. */
  manageBilling: "billing.openPortal",
} as const;

/** `cmux.cloud.billing.status`: only JSON `true` means the latest payment failed. */
export interface BillingStatus {
  payment_past_due?: boolean;
}

export interface PreviewShareResult {
  confirmed?: boolean;
  machine_id?: string;
  port?: number;
  linkId?: string;
  url?: string;
  expiresAt?: number;
  revoked?: boolean;
}

/**
 * Account ops no catalog declares yet (first-party-apps/cloud/README.md "Gaps"). No server serves them:
 * each answers unknown-op and the page shows "Not available yet".
 */
export const AccountOps = {
  signIn: "cmux.cloud.auth.sign_in",
  signOut: "cmux.cloud.auth.sign_out",
  teamList: "cmux.cloud.team.list",
  teamSelect: "cmux.cloud.team.select",
} as const;

/**
 * The public plans page. "See plans" links it while billing is unbuilt (`cloud.billing.checkout` answers
 * owner.unreachable); switch it back to checkout when billing lands.
 */
export const PLANS_URL = "https://cmux.com/pricing";

/**
 * Host actions that are not Cloud ops. `cloud.browser.open` answers a proxy route and opens no tab; the browser host
 * opens it via `browser.tab.open {url, machineStore, engine: "cef"}`, where `machineStore` carries the proxy.
 * Only CEF honors a machine store; WebKit refuses with a typed error. README "Host gaps": not served yet.
 */
export const HostActions = {
  browserTabOpen: "browser.tab.open",
} as const;

/** The native UI op that runs a registry action in the hosting app (react-pages.md 1.3). */
export const ACTION_RUN = "cmux.app.action.run";
/** App to page: the dispatcher delivered a page command (`find`, `focusSearch`). */
export const PAGE_COMMAND = "cmux.page.command";

/**
 * Ops the page never calls itself: the server runs them only for origin `user` (`ops/mod.rs` `Kind::UserOnly`:
 * money, destructive, one-way migration/upgrade; D-MONEY), they touch this Mac's files, or change this client's view.
 * The page asks the host via `cmux.app.action.run {action: <op>, args}`; the host shows the native sheet, stamps
 * origin user and runs it (page JS cannot prove a gesture). Answer: `{confirmed: false}` if declined, else
 * `{confirmed: true, value}` with the op's answer under `value` ([`confirmedValue`](./store.ts)).
 */
export const CONFIRMED_ACTIONS = new Set<string>([
  CloudOps.machineDelete,
  CloudOps.machineArchiveDelete,
  CloudOps.machineConnect,
  CloudOps.snapshotRestore,
  CloudOps.snapshotDelete,
  AccountOps.signIn,
  AccountOps.signOut,
]);

export const NATIVE_ACTIONS = new Set<string>([
  AccountOps.signIn,
  AccountOps.signOut,
  CloudOps.machineCreate,
  CloudOps.machineResize,
  CloudOps.machineDelete,
  CloudOps.machineArchiveDelete,
  CloudOps.machineUpgrade,
  CloudOps.machineConnect,
  CloudOps.snapshotCreate,
  CloudOps.snapshotRestore,
  CloudOps.snapshotDelete,
  CloudOps.billingCheckout,
  CloudOps.migrationStart,
  CloudOps.fsRemove,
  CloudOps.filePush,
  CloudOps.filePull,
]);

/** Server error codes the page reads (server `api/error.rs`, `fs/mod.rs`). */
export const CloudErrors = {
  notFound: "cmux.cloud.not_found",
  unsupported: "cmux.cloud.unsupported",
  planRequired: "cmux.cloud.plan_required",
  quotaExceeded: "cmux.cloud.quota_exceeded",
  sizeLocked: "cmux.cloud.size_locked",
  /** The team hit its spending cap: `{spent_usd, cap_usd, period_end, pause_at}`. */
  spendCapReached: "cmux.cloud.spend_cap_reached",
  /** The member spent their monthly budget: `{spent_usd, limit_usd}`. */
  memberBudgetReached: "cmux.cloud.member_budget_reached",
  /** No machine image configured for this deployment yet (dev until the image lane has one). */
  noSnapshotConfigured: "cmux.cloud.no_snapshot_configured",
  fileOpsBusy: "cmux.cloud.file_ops_busy",
  fileTooLarge: "cmux.cloud.file_too_large",
  /** More than 4 transfers at once: nothing ran; retry later. */
  transferBusy: "cmux.cloud.transfer_busy",
  /** Backend machine and size refusals (`cloud.machine.*`, `cloud.size.grow_only`). */
  notRunning: "cmux.cloud.not_running",
  notPaused: "cmux.cloud.not_paused",
  machineBusy: "cmux.cloud.machine_busy",
  sizeGrowOnly: "cmux.cloud.size_grow_only",
  linkInstallRefused: "cmux.cloud.link_install_refused",
} as const;

/** Codes meaning "the owner does not serve this op yet", not a request failure. */
const UNSUPPORTED_CODES = new Set([
  CloudErrors.unsupported,
  "cmux.cloud.unknown_op",
  "cmux.protocol.unknown_op",
  "cmux.app.unknown_action",
  "operation.unsupported",
]);

const codeOf = (error: unknown) => (error as { code?: unknown } | null)?.code;

export function isUnsupported(error: unknown): boolean {
  const code = codeOf(error);
  return typeof code === "string" && UNSUPPORTED_CODES.has(code);
}

/** The item to delete or remove is already gone (`*.not_found`, daemon `fs.not_found`): the outcome asked for. */
export function isGone(error: unknown): boolean {
  return codeOf(error) === CloudErrors.notFound;
}

/**
 * A typed plan refusal (contract 1.5), or a start refused by the team's spending cap or member budget
 * (cmuxterm-hq#8205). The backend computes it; the page never does.
 */
export interface PlanRefusal {
  kind: "plan_required" | "quota_exceeded" | "size_locked" | "spend_cap" | "member_budget";
  limit?: number;
  used?: number;
  /** Spend refusals: dollars spent, the cap or budget, and when the period resets. */
  spentUsd?: number;
  capUsd?: number;
  periodEnd?: number;
  /**
   * The plan "See plans" checks out: `details.plan`, else `CloudPlan.upgrade_plan`. Absent when neither names one
   * (null = no plan lifts the limit): the sentence shows alone.
   */
  plan?: string;
}

const PLAN_KINDS: Record<string, PlanRefusal["kind"]> = {
  [CloudErrors.planRequired]: "plan_required",
  [CloudErrors.quotaExceeded]: "quota_exceeded",
  [CloudErrors.sizeLocked]: "size_locked",
  [CloudErrors.spendCapReached]: "spend_cap",
  [CloudErrors.memberBudgetReached]: "member_budget",
};

/**
 * Backend spend codes, also read from `upstream_code`: a server older than the cap answers them as
 * `protocol_error` with the backend code kept.
 */
const UPSTREAM_SPEND_KINDS: Record<string, PlanRefusal["kind"]> = {
  "cloud.spend_cap.reached": "spend_cap",
  "cloud.member_budget.reached": "member_budget",
};

const finiteNumber = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) ? value : undefined;

/**
 * The plan refusal of `error`, from its code and `details` (`{limit, used}`, `{plan}`).
 * `upgradePlan` (`CloudPlan.upgrade_plan`) is offered when the error names none.
 */
export function planRefusal(error: unknown, upgradePlan?: string | null): PlanRefusal | undefined {
  const code = codeOf(error);
  const upstream = (error as { upstream_code?: unknown } | null)?.upstream_code;
  const kind =
    (typeof code === "string" ? PLAN_KINDS[code] : undefined) ??
    (typeof upstream === "string" ? UPSTREAM_SPEND_KINDS[upstream] : undefined);
  if (!kind) return undefined;
  const details = (error as { details?: unknown }).details;
  const d = details && typeof details === "object" ? (details as Record<string, unknown>) : {};
  if (kind === "spend_cap" || kind === "member_budget") {
    // No plan lifts a spend refusal: an admin raises the cap/budget, or the period resets.
    const spentUsd = finiteNumber(d.spent_usd);
    const capUsd = finiteNumber(kind === "spend_cap" ? d.cap_usd : d.limit_usd);
    const periodEnd = finiteNumber(d.period_end);
    return {
      kind,
      ...(spentUsd !== undefined ? { spentUsd } : {}),
      ...(capUsd !== undefined ? { capUsd } : {}),
      ...(periodEnd !== undefined ? { periodEnd } : {}),
    };
  }
  const plan = typeof d.plan === "string" && d.plan ? d.plan : upgradePlan || undefined;
  return {
    kind,
    ...(typeof d.limit === "number" ? { limit: d.limit } : {}),
    ...(typeof d.used === "number" ? { used: d.used } : {}),
    ...(plan ? { plan } : {}),
  };
}

/** The host's answer to a confirmation action; a declined sheet is `confirmed: false`. */
export interface ActionRunResult {
  confirmed?: boolean;
}

/** `cloud.file.push`/`pull` answer at once; the copy runs on afterward. */
export interface TransferStarted {
  ok?: true;
  transfer: string;
  state: "running";
  machine: string;
  path: string;
  localPath?: string;
}

/** The host's answer to push or pull: the op's answer, or a declined sheet. */
export type TransferActionResult = ActionRunResult & Partial<TransferStarted>;

/** One `cmux.cloud.file.transfer.changed` event: a transfer ended. */
export interface TransferChanged {
  transfer: string;
  machine: string;
  direction: "push" | "pull";
  path: string;
  localPath?: string;
  state: "done" | "failed" | "cancelled";
  bytes?: number;
  error?: { code: string; message?: string; retryable?: boolean };
}

/**
 * The catalog's machine status plus the page's own `unknown` for unrecognized statuses (`normalizeMachine`).
 * The wire never sends `unknown`.
 */
export type MachineStatus = Wire.CloudMachineStatus | "unknown";

/** A machine size. Create and resize send at least one field; the plan decides which are allowed. */
export type MachineSize = Wire.CloudMachineSize;

/** A VM's latest guest disk report: MiB values, `observed_at` in epoch ms. */
export interface CloudDiskHealth {
  /** Computed by the Cloud API after validating capacity fields. */
  readonly state?: "healthy" | "warning" | "unknown";
  readonly free_mb: number;
  readonly used_mb: number;
  readonly total_mb: number;
  readonly floor_mb: number;
  readonly top_users: ReadonlyArray<{ readonly path: string; readonly used_mb: number }>;
  readonly observed_at: number;
  /** The disk bar the server computes (cmux-cloud-disk); older servers omit it. */
  readonly bar?: CloudDiskBar;
}

/**
 * The disk bar as cmux-cloud-disk's `DiskView` serializes it: GB to one place, segments left to right with
 * widths in parts of 1000. The page draws it as given.
 */
export interface CloudDiskBar {
  readonly state: "allocated" | "ok" | "almost_full";
  readonly total_gb: number;
  readonly used_gb?: number;
  readonly free_gb?: number;
  readonly segments: ReadonlyArray<{
    readonly kind: "system" | "project" | "caches" | "used" | "free";
    readonly bytes: number;
    readonly gb: number;
    readonly width: number;
  }>;
  /** English for the CLI and tests; the page words its own from the numbers. */
  readonly label: string;
  readonly text: string;
}

/**
 * `CloudMachine` as the catalog declares it, with status widened to `unknown`. Owner: the team's CloudDO.
 * Optional parts are read defensively (`?.`, `??`): older servers omit fields.
 */
export type CloudMachine = Omit<Wire.CloudMachine, "status"> & {
  readonly status: MachineStatus;
  /** Optional until the Cloud projection receives a VM health report. */
  readonly disk_health?: CloudDiskHealth | null;
  /** Who started it (cmux-platform `MachineOrigin`); a surge slot is `{kind: "person", label: "Surge"}`. */
  readonly origin?: { readonly kind?: string; readonly label: string } | null;
};

/**
 * The latest surge (cmux-platform RFD 0025), computed by the server from its machine projection
 * (`ops/surge.rs`) and added to the list's last page.
 */
export interface CloudSurge {
  /** When the surge's first machine was created (ms). */
  readonly started_at: number;
  /** Its machines still listed. */
  readonly count: number;
  /** Machines that came up (running, or paused after running). */
  readonly ready: number;
  /** Machines still provisioning or starting: the surge's queue. */
  readonly starting: number;
  readonly failed: number;
  /** No machine is still provisioning or starting. */
  readonly drained: boolean;
  /** Start to last machine running (ms); absent until known. */
  readonly last_ready_ms?: number;
  /** Its machine ids, newest first. */
  readonly machines: readonly string[];
}

export interface MachineListResult {
  machines: CloudMachine[];
  /** More machines follow: list again with this cursor. */
  next_cursor?: string | null;
  /** The projection revision; watch events at or below it are already in the page. */
  revision: number;
  /** Last page only: the latest surge, if listed (older servers send none). */
  surge?: CloudSurge;
}

/** One `cmux.cloud.machine.watch` event. Events of one projection change share its revision. */
export type MachineEvent =
  | { type: "upsert"; revision: number; machine: CloudMachine }
  | { type: "removed"; revision: number; id: string };

/**
 * A machine mutation's answer (create, rename, start, pause, resize, idle policy, upgrade, snapshot restore):
 * the record and its projection revision. If the page's mirror has that revision, the intent settles without a refetch.
 */
export interface MachineResult {
  machine: CloudMachine;
  revision: number;
}

/** A delete's answer; a retry after the delete answers the same. */
export type DeletedResult = Result<"cloud.machine.delete">;

/** `CloudSnapshot` as the catalog declares it. */
export type CloudSnapshot = Wire.CloudSnapshot;

export interface SnapshotListResult {
  snapshots: CloudSnapshot[];
}

export interface SnapshotResult {
  snapshot: CloudSnapshot;
}

/** `CloudPlan`: limits and usage in one record (`cloud.usage.get` folded in). No plan logic here. */
export type CloudPlan = Wire.CloudPlan;

/** `CloudPlan.retention`: the cleanup in force, the team's numbers and the caller's email choice. */
export type CloudRetention = Wire.CloudRetention;

/** The team's cleanup numbers (`cloud.retention.set {settings}`), each optional. */
export type RetentionOverrides = Wire.CloudRetentionOverrides;

/** Why the platform deletes a machine at `evict_at`. */
export type DeleteReason = Wire.CloudDeleteReason;

/** `cloud.billing.checkout {plan}`: the host opens the https URL in the browser. */
export type CheckoutResult = Result<"cloud.billing.checkout">;

/** `cloud.usage.current`: this month's usage, price and payment method on file. */
export type CloudUsage = Result<"cloud.usage.current">;

/** `cloud.migration.status` (contract 4). */
export type MigrationStatus = Result<"cloud.migration.status">;

export type MigrationState = MigrationStatus["state"];

/** `cloud.migration.start`: one way, per user. */
export type MigrationStarted = Result<"cloud.migration.start">;

/** `cloud.machine.create` params (contract 1.3), without the key. */
export type CreateMachineArgs = Wire.CloudOps["cloud.machine.create"]["params"];

/** `cloud.fs.list` entries and `cloud.fs.stat` answer (server `fs/files.rs` `Entry`). */
export interface FsEntry {
  /** The entry name (list) or absent (stat). */
  name?: string;
  /** The full path (stat). */
  path?: string;
  kind: "file" | "directory" | "symlink" | "other";
  size?: number | null;
  mode?: number | null;
  /** Epoch milliseconds. */
  modifiedAt?: number | null;
  /** The daemon's revision, for a `baseRevision` write (stat only). */
  revision?: string;
}

export interface FsListResult {
  path: string;
  entries: FsEntry[];
}

export interface FsReadResult {
  path: string;
  dataBase64: string;
  size: number;
}

export interface FsWriteResult {
  ok: true;
  path: string;
  size: number;
  revision?: string | null;
}

export type PortForwardScheme = "http" | "https";

/** A port forward on this Mac (`cloud.port.list` items, `cloud.port.forward` answer). */
export interface PortForward {
  machine: string;
  port: number;
  host: "127.0.0.1";
  /** Connect here, on 127.0.0.1 only. */
  localPort: number;
  scheme: PortForwardScheme;
  url: string;
  generation: number;
  state: "up" | "down";
  reason?: string | null;
}

export interface PortListResult {
  forwards: PortForward[];
}

/** Args of `HostActions.browserTabOpen`; the host derives the store key from `machine`. */
export interface BrowserTabOpenArgs {
  url: string;
  incarnation: number;
  generation: number;
  machineStore: { machine: string; machineName: string; proxy: BrowserRoute["proxy"] };
  engine: "cef";
}

/** `cloud.browser.open`: a proxy route to the machine's localhost and the URL to load through it. */
export interface BrowserRoute {
  machine: string;
  proxy: {
    kind: "http" | "socks5";
    host: "127.0.0.1";
    port: number;
    /** Random per-route credentials forwarded only to the native browser host. */
    username: string;
    password: string;
  };
  url: string;
  incarnation: number;
  generation: number;
}

export interface CloudTeam {
  id: string;
  name: string;
}

/** One `cmux.cloud.auth.watch` event: the app's account (`user`, `team` null when signed out). */
export interface AccountEvent {
  signedIn: boolean;
  user?: string | null;
  team?: string | null;
  /** Signed out: what Sign In signs in to ("Signs in to cmux.com"), set by the app; absent from older hosts. */
  signInBackend?: string | null;
}

/** `cloud.auth.status`: the host answers from its own sign-in. */
export interface AuthStatus {
  signedIn: boolean;
  team?: string | null;
}
