// Wire names and types of the `cmux.cloud` namespace as the Cloud app server `cmux-cloud` answers
// them in the `cmux.wire/1` era (plans/cmux-next/cloud-client-contract.md 1.2 and 1.3; server:
// first-party-apps/cloud/server/src/ops/*.rs and src/api/models.rs). Records are the backend's
// snake_case. The op list is the server's (`ops/mod.rs` OPS) minus what the page does not call;
// the client-only ops (files, ports, browser) keep the catalog fragment's camelCase fields.
// Mutations carry `idempotency_key` in their params (the page envelope rule, react-pages.md); the
// host moves it to the op request's key.

// The backend records (machine, snapshot, plan, migration) are the catalog's generated types
// (clients/ts/cloud/src/generated.ts, from backend/catalog/cloud-operations.json): type-only, so
// nothing of the client ships in the page bundle.
import type * as Wire from "../../../../clients/ts/cloud/src/generated";

/** The catalog's answer of one op. */
type Result<Op extends Wire.CloudOpName> = Wire.CloudOps[Op]["result"];

export const CloudOps = {
  authStatus: "cmux.cloud.auth.status",
  /**
   * Event stream: the app's account changed (a sign-in or sign-out anywhere in the app, a restored
   * session, a team switch). The first event is the current account; the page reads `authStatus`
   * again on each one. A host that does not serve it answers an unknown op, and the page goes on.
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
  /** Pin a machine so nothing deletes it automatically (`keep: false` unpins it). */
  machineKeep: "cmux.cloud.machine.keep",
  /** Archive a paused machine's disk (a snapshot with `archive_of`), then delete the machine. */
  machineArchiveDelete: "cmux.cloud.machine.archive_delete",
  /** The team's cleanup numbers (a team admin) and the caller's email heads-up. */
  retentionSet: "cmux.cloud.retention.set",
  machineUpgrade: "cmux.cloud.machine.upgrade",
  machineConnect: "cmux.cloud.machine.connect",
  snapshotList: "cmux.cloud.snapshot.list",
  snapshotCreate: "cmux.cloud.snapshot.create",
  snapshotRestore: "cmux.cloud.snapshot.restore",
  snapshotDelete: "cmux.cloud.snapshot.delete",
  planGet: "cmux.cloud.plan.get",
  /**
   * The team's Cloud usage this month and its price (cmux-platform metering, through the Cloud app server):
   * awake vCPU and memory seconds, disk held while paused, `usd` per meter and in total, uncounted `gaps`,
   * whether a card is on file and whether payments run in test mode. The page shows `usd`; it prices nothing.
   */
  usageCurrent: "cmux.cloud.usage.current",
  billingCheckout: "cmux.cloud.billing.checkout",
  /**
   * The host's read of the account's billing (`billing.status`, cmux.com's `GET /api/billing/plan`):
   * `{payment_past_due}`, true when the latest renewal failed. Served by the app, not the Cloud app
   * server; a host that does not serve it, a signed-out account or a failed read shows no notice.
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
  /** Event stream: one file transfer ended (`done`, `failed` or `cancelled`). */
  fileTransferChanged: "cmux.cloud.file.transfer.changed",
  /** Event stream: a port forward or browser proxy route closed with its link (`state: "down"`). */
  portChanged: "cmux.cloud.port.changed",
  portList: "cmux.cloud.port.list",
  portForward: "cmux.cloud.port.forward",
  portClose: "cmux.cloud.port.close",
  browserOpen: "cmux.cloud.browser.open",
} as const;

/** Native preview actions. They are intentionally separate from server ops so
 * the Cloud app card can invoke the same share/revoke flow later. */
export const CloudActions = {
  previewShare: "cloudPreviewShare",
  previewRevoke: "cloudPreviewRevoke",
  /** Manage Billing: the app's `billing.openPortal`, the page `cmux billing portal` opens. */
  manageBilling: "billing.openPortal",
} as const;

/** `cmux.cloud.billing.status`: only a JSON `true` means the latest payment failed. */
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
 * Account ops no catalog declares yet (first-party-apps/cloud/README.md "Gaps": the host credential
 * owner will). No server serves them: each answers an unknown-op error, and the page shows "Not
 * available yet" for it.
 */
export const AccountOps = {
  signIn: "cmux.cloud.auth.sign_in",
  signOut: "cmux.cloud.auth.sign_out",
  teamList: "cmux.cloud.team.list",
  teamSelect: "cmux.cloud.team.select",
} as const;

/**
 * The public plans page. "See plans" runs the plan's checkout (`cloud.billing.checkout {plan}`, the classic
 * cmux.com checkout behind the platform's CLOUD_BILLING_CLASSIC_CHECKOUT); it links this page when no plan is
 * named or the deployment answers `cloud.billing.off` (payments not open).
 */
export const PLANS_URL = "https://cmux.com/next/pricing";

/**
 * Host actions that are not Cloud ops. `cloud.browser.open` answers a proxy route and opens no tab;
 * the browser host (owned by the browser lead) opens it: `browser.tab.open {url, machineStore,
 * engine: "cef"}`, where `machineStore` (the tab configuration's BrowserMachineStore) carries the
 * proxy. Only CEF honors a machine store; WebKit refuses a proxied configuration with a typed error.
 * README "Host gaps": the host does not serve this action yet.
 */
export const HostActions = {
  browserTabOpen: "browser.tab.open",
} as const;

/** The native UI op that runs a registry action in the hosting app (react-pages.md 1.3). */
export const ACTION_RUN = "cmux.app.action.run";
/** App to page: the dispatcher delivered a page command (`find`, `focusSearch`). */
export const PAGE_COMMAND = "cmux.page.command";

/**
 * Ops the page never calls itself. The server runs them only for origin `user` (`ops/mod.rs`
 * `Kind::UserOnly`: money, destructive, and the one-way migration and upgrade; decision D-MONEY),
 * or they reach files of this Mac, or they change this client's view. The page asks the host to run
 * them as a catalog action (`cmux.app.action.run {action: <op>, args}`): the host shows the native
 * confirmation sheet (or file panel), stamps origin user and runs the op. Page JavaScript cannot
 * prove a gesture. The host answers the op's result fields at the top level, or `{confirmed: false}`
 * for a declined sheet.
 */
/**
 * The native actions the host runs behind its own confirmation sheet (PageDescriptor.cloud `confirmedOps`,
 * PageProviders `runConfirmed`): their answer is `{confirmed: false}` or `{confirmed: true, value}`, the op's
 * own answer under `value` ([`confirmedValue`](./store.ts)).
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

/** Server error codes the page reads (first-party-apps/cloud/server/src/api/error.rs, fs/mod.rs). */
export const CloudErrors = {
  notFound: "cmux.cloud.not_found",
  unsupported: "cmux.cloud.unsupported",
  planRequired: "cmux.cloud.plan_required",
  quotaExceeded: "cmux.cloud.quota_exceeded",
  sizeLocked: "cmux.cloud.size_locked",
  /** The team reached its spending cap: `{spent_usd, cap_usd, period_end, pause_at}` (cmux-platform SpendCap.ts). */
  spendCapReached: "cmux.cloud.spend_cap_reached",
  /** The member spent their own monthly budget: `{spent_usd, limit_usd}`. */
  memberBudgetReached: "cmux.cloud.member_budget_reached",
  /** No machine image is configured for this deployment yet (dev until the image lane has one). */
  noSnapshotConfigured: "cmux.cloud.no_snapshot_configured",
  fileOpsBusy: "cmux.cloud.file_ops_busy",
  fileTooLarge: "cmux.cloud.file_too_large",
  /** More than 4 transfers at once: nothing ran, the same action may run again later. */
  transferBusy: "cmux.cloud.transfer_busy",
  /** The backend's machine and size refusals (`cloud.machine.*`, `cloud.size.grow_only`). */
  notRunning: "cmux.cloud.not_running",
  notPaused: "cmux.cloud.not_paused",
  machineBusy: "cmux.cloud.machine_busy",
  sizeGrowOnly: "cmux.cloud.size_grow_only",
  linkInstallRefused: "cmux.cloud.link_install_refused",
} as const;

/** Error codes that mean "the owner does not serve this op yet" (not a failure of the request). */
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

/**
 * The item a delete or remove names is not there (`cloud.machine.not_found`,
 * `cloud.snapshot.not_found`, a daemon `fs.not_found`): the outcome the person asked for.
 */
export function isGone(error: unknown): boolean {
  return codeOf(error) === CloudErrors.notFound;
}

/**
 * A typed plan refusal (contract 1.5), or a start the team's spending cap or the member's own budget refused
 * (cmuxterm-hq#8205). The backend reads the plan and the spend; the page never computes one.
 */
export interface PlanRefusal {
  kind:
    | "plan_required"
    | "quota_exceeded"
    | "size_locked"
    | "spend_cap"
    | "member_budget"
    | "pool_used"
    | "pool_week_used";
  limit?: number;
  used?: number;
  /** Spend refusals: US dollars spent, the team's cap or the member's budget, and when the period resets. */
  spentUsd?: number;
  capUsd?: number;
  periodEnd?: number;
  /** `pool_week_used`: when the next quarter of the month's hours is released (cmux-platform Plan.ts poolReleaseAt). */
  nextReleaseAt?: number;
  /**
   * The plan "See plans" checks out: the error's `details.plan`, else `CloudPlan.upgrade_plan`.
   * Absent when neither names one (null = no plan lifts the limit): the sentence shows alone.
   */
  plan?: string;
}

const PLAN_KINDS: Record<string, PlanRefusal["kind"]> = {
  [CloudErrors.planRequired]: "plan_required",
  [CloudErrors.quotaExceeded]: "quota_exceeded",
  [CloudErrors.sizeLocked]: "size_locked",
  [CloudErrors.spendCapReached]: "spend_cap",
  [CloudErrors.memberBudgetReached]: "member_budget",
  "cmux.cloud.pool_used": "pool_used",
  "cmux.cloud.pool_week_used": "pool_week_used",
};

/**
 * The backend's own spend codes, read from `upstream_code` too: an app server older than the cap answers them as
 * `protocol_error` (an op that did not declare them yet) with the backend code kept.
 */
const UPSTREAM_SPEND_KINDS: Record<string, PlanRefusal["kind"]> = {
  "cloud.spend_cap.reached": "spend_cap",
  "cloud.member_budget.reached": "member_budget",
  // A NEXT plan's hours (cmux-platform PoolEnforce.ts POOL_USED / POOL_WEEK_USED): the month's, or this week's release.
  "cloud.pool.used": "pool_used",
  "cloud.pool.week_used": "pool_week_used",
};

const finiteNumber = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) ? value : undefined;

/**
 * The plan refusal of `error`, read from its code and `details` (`{limit, used}`, `{plan}`).
 * `upgradePlan` is `CloudPlan.upgrade_plan`: the plan to offer when the error names none.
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
    // No plan lifts a spend refusal: an admin raises the cap or the budget, or the period resets.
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
  if (kind === "pool_used" || kind === "pool_week_used") {
    // The plan's hours: a larger plan lifts them (CloudPlan.upgrade_plan; none on NEXT Max, whose admin sets a spend
    // limit past them instead), or the month resets, or this week's release comes.
    const periodEnd = finiteNumber(d.period_end);
    const nextReleaseAt = finiteNumber(d.next_release_at);
    const plan =
      (typeof d.plan === "string" && d.plan) ||
      (typeof d.upgrade_plan === "string" && d.upgrade_plan) ||
      upgradePlan ||
      undefined;
    return {
      kind,
      ...(periodEnd !== undefined ? { periodEnd } : {}),
      ...(kind === "pool_week_used" && nextReleaseAt !== undefined ? { nextReleaseAt } : {}),
      ...(plan ? { plan } : {}),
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

/** The host's answer to a confirmation action. A declined sheet answers `confirmed: false`. */
export interface ActionRunResult {
  confirmed?: boolean;
}

/** `cloud.file.push` and `cloud.file.pull` answer at once: the copy runs on after the answer. */
export interface TransferStarted {
  ok?: true;
  transfer: string;
  state: "running";
  machine: string;
  path: string;
  localPath?: string;
}

/** The host's answer to a push or pull action: the op's answer, or a declined sheet. */
export type TransferActionResult = ActionRunResult & Partial<TransferStarted>;

/** One event of `cmux.cloud.file.transfer.changed`: the end of one transfer. */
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
 * The catalog's machine status, plus `unknown`: the page's own value for a status it does not know
 * (`normalizeMachine`, like the server's decoder). The wire never sends `unknown`.
 */
export type MachineStatus = Wire.CloudMachineStatus | "unknown";

/** A machine size. Create and resize send at least one field; the plan decides which are allowed. */
export type MachineSize = Wire.CloudMachineSize;

/** A VM's latest guest disk report. Values are MiB and `observed_at` is epoch milliseconds. */
export interface CloudDiskHealth {
  /** Computed by the Cloud API after validating capacity fields. */
  readonly state?: "healthy" | "warning" | "unknown";
  readonly free_mb: number;
  readonly used_mb: number;
  readonly total_mb: number;
  readonly floor_mb: number;
  readonly top_users: ReadonlyArray<{ readonly path: string; readonly used_mb: number }>;
  readonly observed_at: number;
  /** The disk bar the Cloud app server computes from this report (cmux-cloud-disk); older servers omit it. */
  readonly bar?: CloudDiskBar;
}

/**
 * The disk bar as cmux-cloud-disk's `DiskView` serializes it: GB to one place, the segments left to
 * right with their widths in parts of 1000. The page draws it as it is; it computes nothing.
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
  /** English, for the CLI and tests; the page writes its own words from the numbers. */
  readonly label: string;
  readonly text: string;
}

/**
 * `CloudMachine` as the catalog declares it (the generated wire is the only machine type), with the
 * status widened to the page's `unknown`. Owner: the team's CloudDO. The page still reads optional
 * parts defensively (`?.`, `??`), since an older server relays records with fields left out.
 */
export type CloudMachine = Omit<Wire.CloudMachine, "status"> & {
  readonly status: MachineStatus;
  /** Optional until the Cloud projection receives a VM health report. */
  readonly disk_health?: CloudDiskHealth | null;
  /** Who started it, as its create said (cmux-platform `MachineOrigin`); a surge slot is `{kind: "person", label: "Surge"}`. */
  readonly origin?: { readonly kind?: string; readonly label: string } | null;
};

/**
 * The latest surge (cmux-platform RFD 0025), as the Cloud app server computes it from its machine
 * projection (first-party-apps/cloud/server/src/ops/surge.rs) and adds to the list's last page.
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
  /** From the start to the last machine running (ms); absent until it is known. */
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
  /** The last page only: the latest surge, when one is listed (an older server sends none). */
  surge?: CloudSurge;
}

/** One event of `cmux.cloud.machine.watch`. Events of one projection change share its revision. */
export type MachineEvent =
  | { type: "upsert"; revision: number; machine: CloudMachine }
  | { type: "removed"; revision: number; id: string };

/**
 * A machine mutation's answer (create, rename, start, pause, resize, idle policy, upgrade, snapshot
 * restore): the record and the projection revision its change reached. When the page's mirror has
 * that revision, the intent settles without a refetch.
 */
export interface MachineResult {
  machine: CloudMachine;
  revision: number;
}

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

/** `CloudPlan.retention`: the cleanup in force, the team's own numbers and the caller's email choice. */
export type CloudRetention = Wire.CloudRetention;

/** The team's own cleanup numbers (`cloud.retention.set {settings}`), each optional. */
export type RetentionOverrides = Wire.CloudRetentionOverrides;

/** Why the platform deletes a machine at `evict_at`. */
export type DeleteReason = Wire.CloudDeleteReason;

/** `cloud.usage.current`: this month's usage, its price and the payment method on file. */
export type CloudUsage = Result<"cloud.usage.current">;

/** `cloud.migration.status` (contract 4). */
export type MigrationStatus = Result<"cloud.migration.status">;

/** `cloud.migration.start`: one way, per user. */
export type MigrationStarted = Result<"cloud.migration.start">;

/** `cloud.machine.create` params (contract 1.3), without the key. */
export type CreateMachineArgs = Wire.CloudOps["cloud.machine.create"]["params"];

/** `cloud.fs.list` entries and the `cloud.fs.stat` answer (server `fs/files.rs` `Entry`). */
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

/** A port forward on this Mac (`cloud.port.list` items, the `cloud.port.forward` answer). */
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

/** One event of `cmux.cloud.port.changed`: a forward or browser route closed with its link. */
export interface PortChanged {
  machine: string;
  kind: "forward" | "browser";
  port?: number;
  host: "127.0.0.1";
  localPort: number;
  scheme?: PortForwardScheme;
  url?: string;
  generation: number;
  state: "down";
  reason?: string | null;
}

/** The args of `HostActions.browserTabOpen`. The host derives the store key from `machine`. */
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

/** One event of `cmux.cloud.auth.watch`: the app's account (`user` and `team` null when signed out). */
export interface AccountEvent {
  signedIn: boolean;
  user?: string | null;
  team?: string | null;
  /** Signed out: what Sign In signs in to ("Signs in to cmux.com"), made by the app; absent from an older host. */
  signInBackend?: string | null;
}

/** `cloud.auth.status`: the host answers from its own sign-in. */
export interface AuthStatus {
  signedIn: boolean;
  team?: string | null;
}
