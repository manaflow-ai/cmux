// Page-side state owner for Cloud. The machine list is a mirror written only by the owner
// (`cmux.cloud.machine.list` once, then `cmux.cloud.machine.watch` events; no polling) plus one
// ordered log of pending intents (OWNERSHIP-PRINCIPLES "Clients are projections"). Money,
// destructive and view-changing ops are native actions (ops.ts NATIVE_ACTIONS).
import { isPageError, type PageClient, pageError } from "../shared/pageClient";
import { subscribePageStreams } from "../shared/pageStreams";
import { userMessage } from "../shared/userMessage";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { AccountReader } from "./account";
import { SPEND_LIMIT_SET, spendLimitRefusal } from "./pool";
import { connectionFailure } from "./connectionFailure";
import { clearCachedMachines, readCachedMachines, writeCachedMachines, type CacheStorage } from "./machineCache";
import { DetailReader, type MachineDetail } from "./detail";
import { FilesReader } from "./files";
import { TransferWatch, type FileTransfer } from "./transfers";
import { archives, capOffer, noticeKey, readDismissed, writeDismissed, type CapOffer } from "./retention";
import {
  applyEvent,
  defaultMemory,
  keptMachines,
  memoryChoices,
  normalizeMachine,
  settled,
  visibleRows,
  type IntentKind,
  type MachineLayout,
  type MachineRow,
  type PendingIntent,
} from "./model";
import {
  ACTION_RUN,
  AccountOps,
  CloudErrors,
  CloudOps,
  isGone,
  isUnsupported,
  planRefusal,
  type ActionRunResult,
  type AccountEvent,
  type AuthStatus,
  type CloudMachine,
  type CloudPlan,
  type CloudSnapshot,
  type CloudTeam,
  type CreateMachineArgs,
  type MachineEvent,
  type MachineListResult,
  type MachineResult,
  type MigrationStatus,
  type PlanRefusal,
  type PortChanged,
  type RetentionOverrides,
  type SnapshotListResult,
  type CloudUsage,
  type CloudSurge,
} from "./ops";

export type Connection = "connecting" | "connected" | "disconnected" | "failed";

/** First and longest wait before re-reading the page after a failed read. */
export const CLOUD_RESTART_MIN_MS = 1_000;
export const CLOUD_RESTART_MAX_MS = 10_000;

/** The machine watch and first list, as `readList` read them. */
interface ListRead {
  unwatch: () => void;
  /** Listed machines plus events that arrived meanwhile; later events go live. */
  take: () => { machines: CloudMachine[]; revision: number; surge?: CloudSurge };
}

export interface CreateDraft {
  /** One key per sheet: a retry reuses it, so the owner creates once. */
  key: string;
  name: string;
  /** One of the plan's `memory_options_mb`; sent as `size.memory_mb`. */
  memoryMb?: number;
  /** Create from this snapshot (`from_snapshot`) instead of the base image. */
  from_snapshot?: string;
  /** The team's snapshots (`cloud.snapshot.list {}`). */
  snapshots?: CloudSnapshot[];
  /**
   * Snapshot list failed: the sheet re-reads it on its own (CreateSheet.tsx, useAutoRetry), keeping
   * the draft, and says so beside Source only once it lasts. Base image stays choosable. Stays set
   * until a read answers.
   */
  snapshotsFailed?: boolean;
  submitting: boolean;
  error?: string;
  /** The server code of `error`, if any; known codes get the page's own sentence. */
  errorCode?: string;
  /** Backend refused the create for the plan (contract 1.5): a sentence and "See plans". */
  refusal?: PlanRefusal;
  /** Backend cannot create machines yet (no machine image configured). */
  blocked?: "no_snapshot_configured";
  /** Opened from a storefront tier: the new machine opens in a workspace once it runs. */
  openWhenRunning?: boolean;
  /**
   * Create refused at a machines cap: the machine the sheet offers to free first ("Delete NAME and
   * create", "Archive and delete NAME, then create"), or "Pause NAME and create" at the
   * running-machines limit with none idle.
   */
  offer?: CapOffer;
  /** The offered machine is being archived: the create runs once the mirror shows it gone. */
  waitingFor?: string;
}

/** Cloud settings' cleanup row: a save in flight, or why the last was refused. */
export interface RetentionEdit {
  saving: boolean;
  /** Team numbers are a team admin's (`auth.forbidden`). */
  forbidden?: boolean;
  /** A spend limit above $0 requires cmux NEXT Max (`cloud.spend_limit.plan_required`). */
  planRequired?: boolean;
  error?: string;
}

export interface CloudState {
  connection: Connection;
  /**
   * The page lost its link or its first read failed; the store re-reads on its own
   * (`readAgainLater`). Set until a read succeeds, so the page shows one quiet stretch.
   */
  recovering?: true;
  auth?: AuthStatus;
  /** What Sign In signs in to ("Signs in to cmux.com"), from the account stream while signed out. */
  signInBackend?: string;
  loading: boolean;
  machines: CloudMachine[];
  revision: number;
  pending: PendingIntent[];
  rows: MachineRow[];
  teams: CloudTeam[];
  plan?: CloudPlan;
  /**
   * Last plan read failed (not "not served"): the storefront re-reads on its own and, once that
   * lasts, says so (Storefront.tsx, useAutoRetry).
   */
  planFailed?: boolean;
  /** `cloud.migration.status` (contract 4). */
  migration?: MigrationStatus;
  /** Latest payment failed (`cmux.cloud.billing.status`): the plan shows a notice. */
  paymentPastDue?: boolean;
  /** This month's usage and price (`cloud.usage.current`); absent until read or not served. */
  usage?: CloudUsage;
  /** Last usage read failed (not "not served"): the panel offers Retry. */
  usageFailed?: boolean;
  /** Checkout said payments are not open yet (`cloud.billing.off`): no Add payment method button. */
  paymentOff?: boolean;
  /** "Later" hid the classic migration banner for this account (kept in this browser, account.ts). */
  migrationDismissed: boolean;
  /** Plan refusal of a change outside the create sheet (start, resize, snapshot). */
  refusal?: PlanRefusal;
  /** Restore the backend cannot serve yet (no machine image configured). */
  blocked?: "no_snapshot_configured";
  selection?: string;
  detail?: MachineDetail;
  /** Storefront (`#/get`): what a cloud machine gives, plan sizes and Get. */
  view: CloudView;
  /** Machine created from the storefront: connected once the mirror shows it running. */
  openWhenRunning?: string;
  create?: CreateDraft;
  error?: string;
  /** The server code of `error`, if any; known codes get the page's own sentence. */
  errorCode?: string;
  layout: MachineLayout;
  /** Ops and native actions the owner answered as not served: "Not available yet". */
  unavailable: string[];
  /** This session's file transfers, running and ended (`cloud.file.transfer.changed`). */
  transfers: FileTransfer[];
  /** Team archive snapshots (`archive_of`), newest first: restorable machines the platform deleted. */
  archives: CloudSnapshot[];
  /** Latest surge from the last list read (surge card); absent when none. */
  surge?: CloudSurge;
  /** Retention notices dismissed in this browser (`machine:notice.at`); each shows once. */
  dismissed: ReadonlySet<string>;
  /** The cleanup settings' last save. */
  retention?: RetentionEdit;
  /** Spend limit's last save (pool.ts; host confirms). */
  spendLimit?: RetentionEdit;
}

/** `machines` is the list; `get` is the storefront. */
export type CloudView = "machines" | "get";

/** View from the URL fragment: `#/get` is the storefront, anything else the list. */
export function parseView(hash: string): CloudView {
  return hash.replace(/^#\/?/, "").split("?", 1)[0] === "get" ? "get" : "machines";
}

export interface CloudStoreOptions {
  newKey?: () => string;
  /**
   * Where the last machine list is kept (machineCache.ts), so a opening page draws it in its first
   * frame. Absent (tests, gallery): nothing kept.
   */
  cache?: CacheStorage;
  layout?: MachineLayout;
  view?: CloudView;
}

/** Host's answer to a native machine action: the op's fields, or a declined sheet. */
type MachineActionResult = ActionRunResult & Partial<MachineResult> & { made_room?: { machine?: CloudMachine } };

export class CloudStore {
  private state: CloudState;
  private readonly listeners = new Set<() => void>();
  private started = false;
  private unwatch?: () => void;
  /** Port change stream (`cmux.cloud.port.changed`): lives for the signed-in session. */
  private unwatchPorts?: () => void;
  /** Session whose port-change subscribe is in flight, if any. */
  private watchingPorts?: number;
  /** Account stream (`cmux.cloud.auth.watch`): lives from start to stop. */
  private unwatchAuth?: () => void;
  /** Host `cmux.page.connection` stream: first listener to last. */
  private unwatchLink?: () => void;
  /** Bumped when the last listener leaves; a link subscribe answering after that closes itself. */
  private linkLifetime = 0;
  /** Bumped by stop; an auth stream subscribing after it is closed at once. */
  private lifetime = 0;
  /** Lifetime whose account subscribe is in flight, if any. */
  private watchingAuth?: number;
  /** The account stream's last event. */
  private lastAccount?: AccountEvent;
  /**
   * Bumped by stop, sign-out, team switch and re-read. Async loads capture it and drop their result
   * (closing their watch) if it changed, so an old account or team never writes state.
   */
  private session = 0;
  /** Bumped by sign-in, sign-out, team switch (not re-read): answers from another account are dropped. */
  private accountEpoch = 0;
  /** Next `start` after a failed page read (`readAgainLater`); cleared by stop. */
  private restart: ReturnType<typeof setTimeout> | undefined;
  /** Consecutive failed page reads; the wait doubles. */
  private restartAttempts = 0;
  /** Inside `stop`: the session it ends is not a failure to re-read. */
  private halting = false;
  /**
   * Cached list's account while shown and unanswered by the owner; the first auth read or account
   * event naming another drops it.
   */
  private seeded?: { team: string | null; user?: string | null };
  /** Kept list's user, until the account stream's first event is checked against it. */
  private cachedUser?: string | null;
  /**
   * User the kept list belongs to: the cache's, then each account event's. Unlike `lastAccount` it
   * survives a stop (reconnect).
   */
  private keptUser?: string | null;
  /** Machines on screen are the owner's answer, not the first-frame cache. */
  private ownerListed = false;
  readonly detail: DetailReader;
  readonly files: FilesReader;
  readonly transfers: TransferWatch;
  readonly account: AccountReader;

  constructor(
    private readonly client: PageClient | null,
    private readonly options: CloudStoreOptions = {},
  ) {
    this.state = {
      connection: client ? "connecting" : "disconnected",
      loading: client !== null,
      machines: [],
      revision: 0,
      pending: [],
      rows: [],
      teams: [],
      migrationDismissed: false,
      layout: options.layout ?? "rows",
      view: options.view ?? "machines",
      unavailable: [],
      transfers: [],
      archives: [],
      dismissed: readDismissed(),
    };
    // Show the last list in the first frame; the owner's answer replaces it in place.
    const cached = client ? readCachedMachines(options.cache) : undefined;
    if (cached) {
      this.seeded = { team: cached.team, user: cached.user };
      this.cachedUser = cached.user;
      this.keptUser = cached.user;
      this.state = {
        ...this.state,
        auth: { signedIn: true, team: cached.team },
        machines: cached.machines,
        revision: cached.revision,
        rows: visibleRows(cached.machines, []),
      };
    }
    const host = {
      get: () => this.state.detail,
      set: (detail: MachineDetail | undefined) => this.set({ detail }),
      fail: (error: unknown) => this.set(failure(error)),
      unsupported: (op: string) => this.markUnavailable(op),
      planRefused: (error: unknown) => this.refused(error),
      usageChanged: () => void this.account.readPlan(this.session),
      canChange: () => this.canChange(),
      key: () => this.key(),
      epoch: () => this.detail.epoch,
    };
    this.detail = new DetailReader(client, host);
    this.transfers = new TransferWatch(client, {
      get: () => this.state.transfers,
      set: (transfers) => this.set({ transfers }),
      ended: (event) => this.files.transferEnded(event),
      unsupported: (op) => this.markUnavailable(op),
    });
    this.files = new FilesReader(client, host, this.transfers);
    this.account = new AccountReader(client, {
      get: () => this.state,
      set: (patch) => this.set(patch),
      session: () => this.session,
      fail: (op, error) => this.fail(op, error),
      unsupported: (op) => this.markUnavailable(op),
      canChange: () => this.canChange(),
      key: () => this.key(),
    });
  }

  getSnapshot = (): CloudState => this.state;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    if (this.listeners.size === 1) {
      void this.followLink();
      void this.start();
    }
    return () => {
      this.listeners.delete(listener);
      if (this.listeners.size === 0) {
        this.linkLifetime += 1;
        this.unwatchLink?.();
        this.unwatchLink = undefined;
        this.stop();
      }
    };
  };

  /** Reads auth; if signed in, watches and lists machines. Idempotent. */
  async start(): Promise<void> {
    if (!this.client || this.started) return;
    this.started = true;
    const session = ++this.session;
    // Account was just signed in (kept list or reconnect): watch and list go out with the account
    // read, one round trip sooner. A not-signed-in answer drops them.
    const early = this.seeded || this.state.auth?.signedIn ? this.readList(session) : undefined;
    early?.catch(() => undefined);
    let auth: AuthStatus;
    try {
      auth = await this.client.call<AuthStatus>(CloudOps.authStatus, {});
    } catch (error) {
      this.dropEarly(early);
      if (session !== this.session) return;
      this.started = false;
      const failed = failure(error);
      const connection = connectionFailure(error);
      // Account unreadable: an unconfirmed kept list leaves (a merely down link keeps it; auth is
      // re-read when the link returns).
      if (connection === "failed" && this.seeded) this.dropSeeded();
      // Re-read on its own (`set` arms `readAgainLater`) whether the link or the owner failed: auth is a
      // read, asking again changes nothing.
      this.set({ ...failed, loading: false, connection });
      return;
    }
    if (session !== this.session) return this.dropEarly(early);
    // Link answers: follow the app's account (each start after a stop subscribes again).
    void this.watchAuth();
    // Back after `readAgainLater`: the old error goes and the page loads as on a first start. Backoff
    // resets only once the whole page read (auth and, if signed in, the list) succeeds.
    const recovered = this.restartAttempts > 0;
    // A kept list of another account/team (or signed out elsewhere) goes before anything shows it.
    if (this.seeded && (!auth.signedIn || (auth.team ?? null) !== this.seeded.team)) this.dropSeeded();
    this.seeded = undefined;
    this.set({
      auth,
      connection: "connected",
      ...(recovered ? { loading: true, error: undefined, errorCode: undefined } : {}),
    });
    if (auth.signedIn) await this.loadSignedIn(session, early);
    else {
      this.dropEarly(early);
      this.set({ loading: false });
    }
    if (session === this.session && this.state.connection === "connected") this.recovered();
  }

  /** Closes the watch of an early read `start` began that the account answer did not use. */
  private dropEarly(early: Promise<ListRead | undefined> | undefined): void {
    void early?.then(
      (read) => {
        if (!read) return;
        if (this.unwatch === read.unwatch) this.unwatch = undefined;
        read.unwatch();
      },
      () => undefined,
    );
  }

  stop(): void {
    this.halting = true;
    this.started = false;
    this.lifetime += 1;
    this.unwatchAuth?.();
    this.unwatchAuth = undefined;
    this.watchingAuth = undefined;
    this.lastAccount = undefined;
    clearTimeout(this.restart);
    this.restart = undefined;
    this.restartAttempts = 0;
    this.endSession();
    this.halting = false;
  }

  /**
   * The page lost its link or a page read failed (on a launch or a daemon restart the daemon or its
   * Cloud relay is not up yet; an owner that answered with an error for a moment): read it all again
   * on its own, 1 s and then doubling to 10 s, so the page comes up once the link and the owner do.
   * Nobody presses anything: every read here is a read, so asking again is never the person's
   * decision (Leo, 2026-11-22: "vacuous decisions like that should be just done"). The connection
   * stays "disconnected" or "failed" meanwhile and `recovering` holds the stretch, which the page
   * shows only once it lasts, as one quiet line (CloudPage.tsx). Armed by `set` on every change into
   * those states; ends with a read that succeeds, and with `stop` (the last listener leaving).
   */
  private readAgainLater(): void {
    clearTimeout(this.restart);
    const delay = Math.min(CLOUD_RESTART_MAX_MS, CLOUD_RESTART_MIN_MS * 2 ** this.restartAttempts++);
    this.restart = setTimeout(() => {
      this.restart = undefined;
      const { connection } = this.state;
      if (this.listeners.size === 0) return;
      // Back another way meanwhile (an event proved the link, a sign-in read it all).
      if (connection !== "disconnected" && connection !== "failed") return this.recovered();
      // Fresh session, keeping what the page shows and the backoff.
      const attempts = this.restartAttempts;
      this.stop();
      this.restartAttempts = attempts;
      void this.start();
    }, delay);
  }

  /** Page read succeeded: re-reads end and the next failure waits 1 s again. */
  private recovered(): void {
    this.restartAttempts = 0;
    clearTimeout(this.restart);
    this.restart = undefined;
    if (this.state.recovering) this.set({ recovering: undefined });
  }

  /** Sign-in is a native browser flow the host runs as origin user (cloud-app.md section 2). */
  async signIn(): Promise<void> {
    if (!this.client || this.state.connection !== "connected") return;
    const session = this.session;
    try {
      const result = await this.client.call<ActionRunResult | null>(ACTION_RUN, {
        action: AccountOps.signIn,
        args: {},
      });
      if (result?.confirmed === false || session !== this.session) return;
      const auth = await this.client.call<AuthStatus>(CloudOps.authStatus, {});
      if (session !== this.session) return;
      this.set({ auth, error: undefined });
      if (auth.signedIn) {
        const next = this.restartSession();
        await this.loadSignedIn(next);
      }
    } catch (error) {
      this.fail(AccountOps.signIn, error);
    }
  }

  async signOut(): Promise<void> {
    if (!this.canChange()) return;
    try {
      const result = await this.client!.call<ActionRunResult | null>(ACTION_RUN, {
        action: AccountOps.signOut,
        args: {},
      });
      if (result?.confirmed === false) return;
    } catch (error) {
      this.fail(AccountOps.signOut, error);
      return;
    }
    this.restartSession();
    void this.detail.load(undefined);
    clearCachedMachines(this.options.cache);
    this.set({ ...signedOutState(), auth: { signedIn: false } });
  }

  async selectTeam(team: string): Promise<void> {
    if (!this.canChange() || team === this.state.auth?.team) return;
    const session = this.restartSession();
    void this.detail.load(undefined);
    this.set({ ...signedOutState(), loading: true });
    try {
      await this.client!.call(AccountOps.teamSelect, {
        team,
        idempotency_key: this.key(),
      });
    } catch (error) {
      if (session !== this.session) return;
      if (!isUnsupported(error)) return this.set({ loading: false, ...failure(error) });
      // Nothing changed at the owner: show the same team again.
      this.markUnavailable(AccountOps.teamSelect);
    }
    try {
      const auth = await this.client!.call<AuthStatus>(CloudOps.authStatus, {});
      if (session !== this.session) return;
      this.set({ auth });
      if (auth.signedIn) await this.loadSignedIn(session);
      else this.set({ loading: false });
    } catch (error) {
      if (session === this.session) this.set({ loading: false, ...failure(error) });
    }
  }

  async select(machine: string | undefined): Promise<void> {
    if (machine === this.state.selection && this.state.detail?.machine === machine) return;
    this.set({ selection: machine });
    await this.detail.load(machine);
  }

  dismissError(): void {
    if (this.state.error || this.state.refusal || this.state.blocked)
      this.set({ error: undefined, refusal: undefined, blocked: undefined });
  }

  /** Page shown again (app active, tab back): re-read billing. */
  refreshBilling(): Promise<void> {
    return Promise.all([this.account.readBilling(this.session), this.account.readUsage(this.session)]).then(() => {});
  }

  /** Retry beside a failed usage read. */
  retryUsage(): Promise<void> {
    return this.account.readUsage(this.session);
  }

  /** Host confirms, then opens the checkout in the browser. */
  addPaymentMethod(): Promise<void> {
    return this.account.checkout();
  }

  /**
   * "See plans" with a plan: the host confirms, then opens that plan's checkout (`cloud.billing.checkout {plan}`),
   * which the platform answers with cmux.com's classic checkout (`/api/billing/checkout?plan=next_*`) when
   * CLOUD_BILLING_CLASSIC_CHECKOUT is on. Payments not open (`cloud.billing.off`) turn "See plans" back into the link.
   */
  checkoutPlan(plan: string): Promise<void> {
    return this.account.checkout(plan);
  }

  /** Manage Billing beside the payment notice. */
  manageBilling(): Promise<void> {
    return this.account.manageBilling();
  }

  /** Re-reads the plan after a failure (storefront asks on its own, useAutoRetry). */
  async retryPlan(): Promise<void> {
    await this.account.readPlan(this.session);
  }

  setView(view: CloudView): void {
    if (view !== this.state.view) this.set({ view });
  }

  // Create sheet.

  /** Opens the create sheet, on `memoryMb` if the plan allows. From a storefront tier (`openWhenRunning`) the machine opens in a workspace once running. */
  openCreate(memoryMb?: number, openWhenRunning = false): void {
    if (!this.canChange() || this.state.create) return;
    const key = this.key();
    const allowed = memoryChoices(this.state.plan).some((choice) => choice.mb === memoryMb && choice.allowed);
    const size = allowed ? memoryMb : defaultMemory(this.state.plan);
    this.set({
      create: {
        key,
        name: "",
        memoryMb: size,
        submitting: false,
        ...(openWhenRunning ? { openWhenRunning } : {}),
      },
    });
    this.loadSnapshots(key);
  }

  /**
   * Re-reads the snapshot list after a failure, keeping the draft. The failure stays until a read
   * answers, so the quiet stretch spans the re-reads.
   */
  retrySnapshots(): void {
    const draft = this.state.create;
    if (!draft?.snapshotsFailed || !this.canChange()) return;
    this.loadSnapshots(draft.key);
  }

  /**
   * `cloud.snapshot.list {}` for draft `key`. The answer lands only on that draft (closed, newer or
   * other-account sheets drop it); failure stays as `snapshotsFailed`.
   */
  private loadSnapshots(key: string): void {
    const onDraft = (patch: Partial<CreateDraft>) => {
      const draft = this.state.create;
      if (draft?.key === key) this.set({ create: { ...draft, ...patch } });
    };
    void this.client!.call<SnapshotListResult>(CloudOps.snapshotList, {}).then(
      ({ snapshots }) => onDraft({ snapshots, snapshotsFailed: undefined }),
      // An owner without a snapshot list has none to offer: Base image only, no failure.
      (error) => onDraft(isUnsupported(error) ? { snapshots: [] } : { snapshotsFailed: true }),
    );
  }

  closeCreate(): void {
    if (this.state.create && !this.state.create.submitting) this.set({ create: undefined });
  }

  updateDraft(patch: Partial<Pick<CreateDraft, "name" | "memoryMb" | "from_snapshot">>): void {
    const draft = this.state.create;
    if (draft && !draft.submitting)
      this.set({
        create: {
          ...draft,
          ...patch,
          error: undefined,
          refusal: undefined,
          blocked: undefined,
          offer: undefined,
        },
      });
  }

  /**
   * `cloud.machine.create {name?, size, from_snapshot?}` as a native action (money op, D-MONEY).
   * Size is the sheet's memory; with none (no plan) nothing is sent.
   */
  async submitCreate(): Promise<void> {
    const draft = this.state.create;
    // Waiting on the make-room archive (Return in a field too): createIfRoom submits once it is gone.
    if (!draft || draft.submitting || draft.waitingFor || !draft.memoryMb || !this.canChange()) return;
    this.set({
      create: {
        ...draft,
        submitting: true,
        error: undefined,
        refusal: undefined,
        blocked: undefined,
        offer: undefined,
      },
    });
    const snapshot = draft.from_snapshot ? draft.snapshots?.find((s) => s.id === draft.from_snapshot) : undefined;
    const name = draft.name.trim() || (snapshot?.name ?? "");
    this.pushIntent({ key: draft.key, kind: "create", name });
    const args: CreateMachineArgs & { idempotency_key: string } = {
      ...(name ? { name } : {}),
      size: { memory_mb: draft.memoryMb },
      ...(draft.from_snapshot ? { from_snapshot: draft.from_snapshot } : {}),
      idempotency_key: draft.key,
    };
    const session = this.session;
    const accountEpoch = this.accountEpoch;
    try {
      const result = await this.client!.call<MachineActionResult | null>(ACTION_RUN, {
        action: CloudOps.machineCreate,
        args,
      });
      if (result?.confirmed === false) {
        this.dropIntent(draft.key);
        if (this.state.create?.key === draft.key) this.set({ create: { ...draft, submitting: false } });
        return;
      }
      // Recorded even after a session restart: intent and sheet must not stay pending. A cleared log
      // (sign-out, team switch) makes these no-ops.
      this.updateIntent(draft.key, {
        result_id: result?.machine?.id,
        replied: true,
        revision: revisionOf(result),
      });
      if (this.state.create?.key === draft.key) this.set({ create: undefined });
      if (session === this.session) this.madeRoom(result?.made_room?.machine);
      // Kept across a re-read while the sheet was open; dropped if the account or team changed.
      if (
        draft.openWhenRunning &&
        result?.machine?.id &&
        accountEpoch === this.accountEpoch &&
        this.state.auth?.signedIn
      ) {
        const id = result.machine.id;
        this.set({ openWhenRunning: id, view: "machines" });
        void this.select(id);
        this.openIfRunning();
      }
      if (session === this.session) void this.account.readPlan(session);
    } catch (error) {
      this.dropIntent(draft.key);
      const refusal = planRefusal(error, this.state.plan?.upgrade_plan);
      const blocked = noImage(error);
      const offer = capOffer(error, this.state.machines);
      const outcome = refusal
        ? { refusal }
        : blocked
          ? { blocked: "no_snapshot_configured" as const }
          : { error: message(error), errorCode: codeOf(error) };
      if (this.state.create?.key === draft.key)
        this.set({
          // A refusal is the key's answer and the server replays it, so the create after making room needs
          // a new key.
          create: {
            ...draft,
            submitting: false,
            waitingFor: undefined,
            ...outcome,
            ...(offer ? { offer } : {}),
            ...(offer || refusal ? { key: this.key() } : {}),
          },
        });
      if (session === this.session && !refusal && !blocked && !offer) this.set(failure(error, false));
    }
  }

  /**
   * Cap offer: free the offered machine, then create. A delete creates once the host answers. An
   * archive and delete keeps the machine until its archive is ready, so the create waits for its
   * `removed` watch event (no timer); the sheet says so.
   */
  async makeRoom(): Promise<void> {
    const draft = this.state.create;
    const offer = draft?.offer;
    if (!draft || !offer || draft.submitting || draft.waitingFor || !this.canChange()) return;
    const action =
      offer.kind === "pause"
        ? CloudOps.machinePause
        : offer.kind === "delete"
          ? CloudOps.machineDelete
          : CloudOps.machineArchiveDelete;
    const key = this.key();
    this.pushIntent({ key, kind: offer.kind, machine: offer.machine });
    this.set({
      create: {
        ...draft,
        submitting: true,
        refusal: undefined,
        error: undefined,
        errorCode: undefined,
      },
    });
    const back = (patch: Partial<CreateDraft>) => {
      const now = this.state.create;
      if (now?.key === draft.key) this.set({ create: { ...now, submitting: false, ...patch } });
    };
    try {
      const args = { machine: offer.machine, idempotency_key: key };
      // A pause is a plain op; delete/archive are confirmed natively. The platform frees the slot on
      // the pause, so the create follows its answer.
      const result =
        offer.kind === "pause"
          ? await this.client!.call<MachineActionResult>(action, args)
          : await this.runNative(action, args);
      if (result?.confirmed === false) {
        this.dropIntent(key);
        return back({});
      }
      this.replied(key, result);
    } catch (error) {
      this.dropIntent(key);
      // A gone machine, or one a pause finds stopped, holds no slot: go on to the create.
      const freed = isGone(error) || (offer.kind === "pause" && codeOf(error) === CloudErrors.notRunning);
      if (!freed && offer.kind === "pause") {
        // A failed pause took nothing: the limit notice and offer stay, and the sheet says why.
        if (connectionFailure(error) === "disconnected") this.set(failure(error));
        return back({
          refusal: draft.refusal,
          error: message(error),
          errorCode: codeOf(error),
        });
      }
      if (!freed) {
        this.fail(action, error);
        return back({ offer: undefined });
      }
    }
    if (offer.kind === "archive" && this.state.machines.some((machine) => machine.id === offer.machine)) {
      // Cancel stays open during the archive: closing drops the waiting create; the archive and delete
      // continues anyway.
      back({ offer: undefined, waitingFor: offer.machine });
      return;
    }
    back({ offer: undefined });
    await this.submitCreate();
  }

  /** The freed machine is gone from the mirror: the create runs now. */
  private createIfRoom(): void {
    const draft = this.state.create;
    if (!draft?.waitingFor || this.state.machines.some((machine) => machine.id === draft.waitingFor)) return;
    this.set({
      create: { ...draft, waitingFor: undefined, submitting: false },
    });
    void this.submitCreate();
  }

  // Automatic cleanup (retention.ts).

  /** Keep pins a machine against automatic deletion; `false` lets its plan's cleanup apply. */
  async keep(machine: string, keep: boolean): Promise<void> {
    await this.machineIntent("keep", machine, CloudOps.machineKeep, { keep }, { keep });
  }

  /**
   * Archive and delete (destructive native action): the platform archives the paused machine's disk
   * as a restorable snapshot, then deletes it. The archive list re-reads once it is gone.
   */
  async archiveDelete(machine: string): Promise<void> {
    await this.machineIntent("archive", machine, CloudOps.machineArchiveDelete, {}, {}, true);
  }

  /** Hides a machine's notice for good in this browser (a newer notice shows again). */
  dismissNotice(machine: string, at: number): void {
    const dismissed = new Set(this.state.dismissed);
    dismissed.add(noticeKey(machine, at));
    writeDismissed(dismissed);
    this.set({ dismissed });
  }

  /** Restores an archive as a new machine named as the original (money op, native). */
  restoreArchive(snapshot: CloudSnapshot): Promise<void> {
    return this.restoreSnapshot(snapshot, snapshot.archive_of?.name ?? undefined);
  }

  /** The caller's email heads-up before one of their machines is deleted. */
  setEmailHeadsUp(on: boolean): Promise<void> {
    return this.setRetention({ email_heads_up: on });
  }

  /** Team cleanup numbers (team admin); `null` returns to the plan's. */
  setTeamRetention(settings: RetentionOverrides | null): Promise<void> {
    return this.setRetention({ settings });
  }

  /**
   * Monthly spend limit past the pool (RFD 0081, pool.ts): a money change, so a native action the
   * host confirms, then the plan re-reads. Team admin only; others are told so.
   */
  async setSpendLimit(usd: number): Promise<boolean> {
    if (!this.canChange() || this.state.spendLimit?.saving) return false;
    const session = this.session;
    this.set({ spendLimit: { saving: true } });
    try {
      // `cloud.plan.spend_limit.set {spend_limit_usd}` answers `{pool}`; the plan is re-read for the rest.
      const result = await this.client!.call<ActionRunResult | null>(ACTION_RUN, {
        action: SPEND_LIMIT_SET,
        args: { spend_limit_usd: usd },
      });
      if (session !== this.session) return false;
      this.set({ spendLimit: undefined });
      if (result?.confirmed === false) return false;
      return await this.account.readPlan(session);
    } catch (error) {
      if (session !== this.session) return false;
      const refusal = spendLimitRefusal(error);
      if (isUnsupported(error) || refusal === "off") {
        this.set({ spendLimit: undefined });
        this.markUnavailable(SPEND_LIMIT_SET);
        return false;
      }
      this.set({
        spendLimit: {
          saving: false,
          ...(refusal === "forbidden"
            ? { forbidden: true }
            : refusal === "plan_required"
              ? { planRequired: true }
              : { error: message(error) }),
        },
      });
      return false;
    }
  }

  private async setRetention(params: {
    email_heads_up?: boolean;
    settings?: RetentionOverrides | null;
  }): Promise<void> {
    if (!this.canChange() || this.state.retention?.saving) return;
    const session = this.session;
    this.set({ retention: { saving: true } });
    try {
      await this.client!.call(CloudOps.retentionSet, {
        ...params,
        idempotency_key: this.key(),
      });
      if (session !== this.session) return;
      this.set({ retention: undefined });
      await this.account.readPlan(session);
    } catch (error) {
      if (session !== this.session) return;
      if (isUnsupported(error)) {
        this.set({ retention: undefined });
        return this.markUnavailable(CloudOps.retentionSet);
      }
      const forbidden = isPageError(error) && error.code === "cmux.cloud.forbidden";
      this.set({
        retention: {
          saving: false,
          ...(forbidden ? { forbidden } : { error: message(error) }),
        },
      });
    }
  }

  /** `cloud.snapshot.list {}`: the team's archives; a failure or older owner shows none. */
  private async readArchives(session: number): Promise<void> {
    if (!this.client) return;
    try {
      const { snapshots } = await this.client.call<SnapshotListResult>(CloudOps.snapshotList, {});
      if (session === this.session) this.set({ archives: archives(snapshots) });
    } catch {
      // The list shows no archives until the next read (page open, a delete).
    }
  }

  // Machine intents.

  async pause(machine: string): Promise<void> {
    await this.machineIntent("pause", machine, CloudOps.machinePause, {});
  }

  async resume(machine: string): Promise<void> {
    await this.machineIntent("start", machine, CloudOps.machineStart, {});
  }

  async rename(machine: string, name: string): Promise<void> {
    const trimmed = name.trim();
    if (!trimmed) return;
    await this.machineIntent("rename", machine, CloudOps.machineRename, { name: trimmed }, { name: trimmed });
  }

  /** Resizes memory to a plan-allowed size: a money op, so native. */
  async resize(machine: string, memoryMb: number): Promise<void> {
    await this.machineIntent(
      "resize",
      machine,
      CloudOps.machineResize,
      { size: { memory_mb: memoryMb } },
      { memoryMb },
      true,
    );
  }

  /** `null` = never pause (sent as 0 seconds). */
  async setIdlePolicy(machine: string, seconds: number | null): Promise<void> {
    await this.machineIntent(
      "idle",
      machine,
      CloudOps.machineIdlePolicySet,
      { idle_seconds: seconds ?? 0 },
      { idle: seconds },
    );
  }

  /** Installs the cmux-next daemon into a classic machine (contract 4.4), after confirmation. */
  async upgrade(machine: string): Promise<void> {
    await this.machineIntent("upgrade", machine, CloudOps.machineUpgrade, {}, {}, true);
  }

  /** New machine from a snapshot (`snapshot.restore`, a money op); pending create until its echo. */
  async restoreSnapshot(snapshot: CloudSnapshot, as?: string): Promise<void> {
    if (!this.canChange()) return;
    const key = this.key();
    const name = as ?? snapshot.name ?? "";
    this.pushIntent({ key, kind: "create", name });
    const session = this.session;
    try {
      const result = await this.runNative(CloudOps.snapshotRestore, {
        snapshot: snapshot.id,
        ...(as ? { name: as } : {}),
        idempotency_key: key,
      });
      if (result?.confirmed === false) return this.dropIntent(key);
      // Recorded even after a session restart, so the pending create row cannot stay.
      this.updateIntent(key, {
        result_id: result?.machine?.id,
        replied: true,
        revision: revisionOf(result),
      });
      if (session === this.session) void this.account.readPlan(session);
    } catch (error) {
      this.dropIntent(key);
      if (session === this.session) this.fail(CloudOps.snapshotRestore, error);
    }
  }

  /** Asks the host for the native delete confirmation; the host runs the delete as origin user. */
  async requestDelete(machine: string): Promise<void> {
    if (!this.canChange()) return;
    const key = this.key();
    this.pushIntent({ key, kind: "delete", machine });
    try {
      const result = await this.client!.call<ActionRunResult | null>(ACTION_RUN, {
        action: CloudOps.machineDelete,
        args: { machine, idempotency_key: key },
      });
      if (result?.confirmed === false) return this.dropIntent(key);
      this.replied(key, result);
      void this.account.readPlan(this.session);
    } catch (error) {
      this.dropIntent(key);
      // `cmux.cloud.not_found`: the owner dropped it and sent `removed`. Nothing failed.
      if (!isGone(error)) this.fail(CloudOps.machineDelete, error);
    }
  }

  /** Opens the machine in the sidebar and a terminal via the host's connect action. */
  async connect(machine: string): Promise<void> {
    await this.native(CloudOps.machineConnect, { machine });
  }

  deleteSnapshot(snapshot: string): Promise<void> {
    return this.detail.deleteSnapshot(snapshot);
  }

  // Internals.

  /**
   * Follows the app's account: sign-in anywhere (also a page opened signed out or before launch
   * restore) shows the machines; sign-out elsewhere clears them. Events only mean "read auth again" (`accountChanged`).
   */
  private async watchAuth(): Promise<void> {
    const lifetime = this.lifetime;
    if (!this.client || this.unwatchAuth || this.watchingAuth === lifetime) return;
    // A subscribe from an earlier lifetime still in flight closes itself when it answers.
    this.watchingAuth = lifetime;
    try {
      const unwatch = await this.client.subscribe<AccountEvent>(CloudOps.authWatch, (event) => {
        if (lifetime !== this.lifetime) return;
        const previous = this.lastAccount;
        this.lastAccount = event;
        const signInBackend = event?.signInBackend ?? undefined;
        if (signInBackend !== this.state.signInBackend) this.set({ signInBackend });
        // A different signed-in user may have the same auth status, so it reloads.
        // The first event is checked against the kept list's user, so another user's list never stays.
        const before =
          previous ?? (this.cachedUser !== undefined ? { signedIn: true, user: this.cachedUser } : undefined);
        this.cachedUser = undefined;
        const switched = !!before?.signedIn && !!event?.signedIn && (before.user ?? null) !== (event.user ?? null);
        const user = event?.signedIn ? (event.user ?? null) : undefined;
        if (user !== this.keptUser) {
          this.keptUser = user;
          // A list kept before the stream named its user is kept again with it; a switch reloads instead.
          if (!switched && this.ownerListed) this.keepList();
        }
        void this.accountChanged(switched);
      });
      if (lifetime !== this.lifetime) return unwatch();
      this.unwatchAuth = unwatch;
    } catch {
      // An older host serves no account stream, or the link is down: the next start subscribes again.
    } finally {
      if (this.watchingAuth === lifetime) this.watchingAuth = undefined;
    }
  }

  /**
   * Reads auth again after an account event. No change if the page already shows that account
   * (own Sign In, own team switch, the stream's first event) unless `switched`; otherwise the old
   * state goes and the new account loads. A failed read restarts like a failed first read
   * (`readAgainLater`), so the event is never lost.
   */
  private async accountChanged(switched = false): Promise<void> {
    // Before the first auth read answered, that read is newer than the event.
    if (!this.client || this.state.connection !== "connected" || !this.state.auth) return;
    const session = this.session;
    let auth: AuthStatus;
    try {
      auth = await this.client.call<AuthStatus>(CloudOps.authStatus, {});
    } catch (error) {
      if (session !== this.session) return;
      // Drop the old account's machines and start again like a first read.
      this.restartSession();
      void this.detail.load(undefined);
      this.started = false;
      // `set` arms `readAgainLater`: the page reads auth again on its own.
      this.set({
        ...signedOutState(),
        auth: undefined,
        ...failure(error),
        connection: connectionFailure(error),
      });
      return;
    }
    const shown = this.state.auth;
    if (session !== this.session || !shown) return;
    if (!switched && shown.signedIn === auth.signedIn && (shown.team ?? null) === (auth.team ?? null)) return;
    const next = this.restartSession();
    void this.detail.load(undefined);
    if (!auth.signedIn) {
      clearCachedMachines(this.options.cache);
      return this.set({ ...signedOutState(), auth });
    }
    this.set({ ...signedOutState(), auth, loading: true });
    await this.loadSignedIn(next);
  }

  private endSession(): void {
    this.session += 1;
    this.unwatch?.();
    this.unwatch = undefined;
    this.unwatchPorts?.();
    this.unwatchPorts = undefined;
    this.watchingPorts = undefined;
    // Without the event stream a running row would never end, so the session's transfers go too.
    this.transfers.stop();
    if (this.state.transfers.length) this.set({ transfers: [] });
  }

  private restartSession(): number {
    this.accountEpoch += 1;
    this.endSession();
    // Another account or team starts with a fresh backoff.
    this.restartAttempts = 0;
    return this.session;
  }

  /**
   * Watches, then lists every page once. `take` merges events that arrived during the list (by
   * revision) and sends later ones live; undefined when the session ended first.
   */
  private async readList(session: number): Promise<ListRead | undefined> {
    const client = this.client!;
    let buffer: MachineEvent[] | null = [];
    let watch: (() => void) | undefined;
    try {
      const unwatch = await client.subscribe<MachineEvent>(CloudOps.machineWatch, (event) => {
        if (session !== this.session) return;
        if (buffer) buffer.push(event);
        else this.onEvent(event);
      });
      if (session !== this.session) {
        unwatch();
        return undefined;
      }
      this.unwatch?.();
      this.unwatch = unwatch;
      watch = unwatch;
      let page = await client.call<MachineListResult>(CloudOps.machineList, {});
      let listed = page.machines.map(normalizeMachine);
      // A full first-to-last listing also lets the owner drop machines it did not see.
      while (page.next_cursor && session === this.session) {
        page = await client.call<MachineListResult>(CloudOps.machineList, { cursor: page.next_cursor });
        listed = [...listed, ...page.machines.map(normalizeMachine)];
      }
      if (session !== this.session) return undefined;
      const last = page.revision;
      const surge = page.surge ?? undefined;
      const take = () => {
        let machines = listed;
        let revision = last;
        for (const event of buffer ?? []) {
          // The list holds its own revision; events of that revision are re-applied (idempotent).
          if (event.revision < revision) continue;
          machines = applyEvent(machines, event);
          revision = event.revision;
        }
        buffer = null;
        // A relist returns every machine as a new object: keep unchanged ones so only changed machines
        // redraw. Events don't need this (applyEvent keeps the others).
        machines = keptMachines(this.state.machines, machines);
        return { machines, revision, surge };
      };
      return { unwatch, take };
    } catch (error) {
      buffer = null;
      // A failed list leaves no watch behind: a re-read or Retry subscribes again, and an early read
      // dropped by a signed-out answer leaves nothing open.
      if (watch) {
        if (this.unwatch === watch) this.unwatch = undefined;
        watch();
      }
      throw error;
    }
  }

  /** Watches and lists (or takes the read `start` began early), then shows the owner's list. */
  private async loadSignedIn(session: number, early?: Promise<ListRead | undefined>): Promise<void> {
    try {
      const read = await (early ?? this.readList(session));
      if (!read || session !== this.session) return;
      const { machines, revision, surge } = read.take();
      this.setMirror(machines, revision, {
        loading: false,
        connection: "connected",
        error: undefined,
        surge,
      });
      void this.watchPorts(session);
      void this.readArchives(session);
    } catch (error) {
      if (session !== this.session) return;
      this.set({ loading: false, connection: "failed", ...failure(error) });
      return;
    }
    await this.account.load(session);
  }

  /** Follows `cmux.cloud.port.changed` so link drops mark forwards down and clear dead browser routes live. */
  private async watchPorts(session: number): Promise<void> {
    if (!this.client || this.unwatchPorts || this.watchingPorts === session) return;
    this.watchingPorts = session;
    try {
      const unwatch = await this.client.subscribe<PortChanged>(CloudOps.portChanged, (event) => {
        if (session !== this.session) return;
        this.detail.onPortChanged(event);
      });
      if (session !== this.session) return unwatch();
      this.unwatchPorts = unwatch;
    } catch {
      // An older host does not serve port change events; the page still reads `cloud.port.list`.
    } finally {
      if (this.watchingPorts === session) this.watchingPorts = undefined;
    }
  }

  private onEvent(event: MachineEvent): void {
    // An event proves the owner is reachable again.
    const patch: Partial<CloudState> = this.state.connection === "disconnected" ? { connection: "connected" } : {};
    if (patch.connection) {
      if (this.started) this.restartAttempts = 0;
      // The drop's own words go too, so a restored link never leaves "not connected" on screen.
      const code = this.state.errorCode;
      if (code && connectionFailure(pageError(code, "")) === "disconnected")
        Object.assign(patch, { error: undefined, errorCode: undefined });
    }
    // Events of one projection change share a revision, so only an older one is stale; one at the
    // mirror's own revision is re-applied, describing the same state.
    if (event.revision < this.state.revision) {
      if (patch.connection) {
        this.set(patch);
        this.detail.retryInterrupted();
      }
      return;
    }
    const target = event.type === "removed" ? event.id : event.machine.id;
    // An answer without a revision (a delete): the owner's next event for that machine is its echo.
    // Answers with a revision settle in setMirror.
    const pending = this.state.pending.filter(
      (intent) => !(intent.replied && intent.revision === undefined && intent.machine === target),
    );
    if (pending.length !== this.state.pending.length) this.state = { ...this.state, pending };
    // A machine removed with an archive (auto cleanup, or archive and delete): the archive lists now.
    const archived =
      event.type === "removed" &&
      this.state.machines.some((machine) => machine.id === event.id && !!machine.delete_reason);
    // The spending cap marks machines (pending pause, pause) only through these events
    // (cmux-platform SpendCap.ts): changed marks re-read the plan so the team's banner follows.
    const capChanged = event.type === "upsert" && capMarksChanged(this.state.machines, event.machine);
    // The first event of a burst draws at once; later ones in its frame only update the mirror, and
    // the frame draws and keeps the list once (`eventFrame`).
    const later = this.eventFrame !== undefined;
    this.setMirror(applyEvent(this.state.machines, event), event.revision, patch, later);
    if (!later) this.eventFrame = nextFrameOrSoon(() => this.flushEventFrame());
    if (archived) void this.readArchives(this.session);
    if (capChanged) void this.readPlanForCap();
  }

  /** One plan read at a time for cap marks: a pause marks every running machine (N events). */
  private capPlanRead: Promise<void> | undefined;
  private capPlanDirty = false;
  private async readPlanForCap(): Promise<void> {
    if (this.capPlanRead) {
      this.capPlanDirty = true;
      return;
    }
    do {
      this.capPlanDirty = false;
      this.capPlanRead = this.account.readPlan(this.session).then(() => undefined);
      await this.capPlanRead;
      this.capPlanRead = undefined;
    } while (this.capPlanDirty);
  }

  /** The owner answered an intent; its result revision settles it once the mirror reaches it. */
  private replied(key: string, result: unknown): void {
    this.updateIntent(key, { replied: true, revision: revisionOf(result) });
  }

  /**
   * The machine the platform paused so a create fits the running-machines limit, per the create's
   * answer. Its row shows paused; the owner's event says the same.
   */
  private madeRoom(paused: CloudMachine | undefined): void {
    if (!paused?.id) return;
    const known = this.state.machines.find((machine) => machine.id === paused.id);
    // An event already past the answer wins: a newer record, or removal (an answer never re-adds
    // a machine the mirror lacks).
    if (!known || Number(known.revision) > Number(paused.revision)) return;
    this.setMirror(
      applyEvent(this.state.machines, {
        type: "upsert",
        revision: this.state.revision,
        machine: paused,
      }),
      this.state.revision,
    );
  }

  /**
   * A burst of watch events (a spending-cap pause marks every running machine; a pool scale-up
   * starts many) updates the mirror per event but draws and writes the kept list once a frame, not
   * N renders and N storage writes (bench/cloud-event-burst.bench.ts). Set while that frame is pending.
   */
  private eventFrame: (() => void) | undefined;
  /** What the frame still owes: a draw and a kept-list write. */
  private owedDraw = false;
  private owedKeep = false;

  private flushEventFrame(): void {
    this.eventFrame = undefined;
    if (this.owedKeep) {
      this.owedKeep = false;
      this.keepList();
    }
    if (this.owedDraw) {
      this.owedDraw = false;
      for (const listener of this.listeners) listener();
    }
  }

  /** `later`: an event inside a burst's frame; the frame draws and keeps the list (`eventFrame`). */
  private setMirror(machines: CloudMachine[], revision: number, patch: Partial<CloudState> = {}, later = false): void {
    const pending = this.state.pending.filter((intent) => !settled(intent, machines, revision));
    // The machine Get just created stays selected until its first event reaches the mirror.
    const gone =
      this.state.selection &&
      this.state.selection !== this.state.openWhenRunning &&
      !machines.some((machine) => machine.id === this.state.selection);
    if (gone) void this.detail.load(undefined);
    this.set(
      {
        machines,
        revision,
        pending,
        rows: visibleRows(machines, pending),
        ...(gone ? { selection: undefined, detail: undefined } : {}),
        ...patch,
      },
      later,
    );
    // A fresh list or the first event after a drop confirms the surviving selection.
    if (patch.connection === "connected") this.detail.retryInterrupted();
    this.openIfRunning();
    this.createIfRoom();
    if (!later) this.keepList();
    else {
      this.ownerListed = true;
      this.owedKeep = true;
    }
  }

  /** Keeps the owner's list for the next open's first frame (machineCache.ts). */
  private keepList(): void {
    this.ownerListed = true;
    const { auth, connection, machines, revision } = this.state;
    if (!this.options.cache || !auth?.signedIn || connection !== "connected") return;
    writeCachedMachines(this.options.cache, {
      team: auth.team ?? null,
      user: this.keptUser,
      machines,
      revision,
    });
  }

  /** The kept list belongs to another account or team: drop it from page and storage. */
  private dropSeeded(): void {
    this.seeded = undefined;
    this.cachedUser = undefined;
    this.keptUser = undefined;
    clearCachedMachines(this.options.cache);
    this.set({ ...signedOutState(), auth: undefined, loading: true });
  }

  /**
   * A machine Get created opens in a workspace (host connect action) once the mirror shows it
   * running; failing or deleting drops the wish. A machine not yet in the mirror keeps it (its
   * first event may follow the reply).
   */
  private openIfRunning(): void {
    const id = this.state.openWhenRunning;
    if (!id) return;
    const machine = this.state.machines.find((m) => m.id === id);
    if (machine?.status === "running") {
      this.set({ openWhenRunning: undefined });
      void this.connect(id);
    } else if (machine?.status === "failed" || machine?.status === "deleting") {
      this.set({ openWhenRunning: undefined });
    }
  }

  /**
   * Sends one machine intent, directly or (`native`) as a host action after confirmation.
   * Returns the owner's result, or undefined after a reject or declined sheet.
   */
  private async machineIntent(
    kind: IntentKind,
    machine: string,
    op: string,
    params: Record<string, unknown>,
    fields: Partial<PendingIntent> = {},
    native = false,
  ): Promise<unknown> {
    if (!this.canChange()) return undefined;
    const key = this.key();
    this.pushIntent({ key, kind, machine, ...fields });
    const session = this.session;
    const args = { machine, ...params, idempotency_key: key };
    try {
      // Recorded even after a session restart, so the intent cannot stay pending.
      const result = native ? await this.runNative(op, args) : await this.client!.call<MachineResult>(op, args);
      if (native && (result as ActionRunResult | null)?.confirmed === false) {
        this.dropIntent(key);
        return undefined;
      }
      this.replied(key, result);
      if (session === this.session && (kind === "start" || kind === "pause" || kind === "resize"))
        void this.account.readPlan(session);
      return result;
    } catch (error) {
      this.dropIntent(key);
      if (session === this.session) this.fail(op, error);
      return undefined;
    }
  }

  /**
   * A native machine action: the host's answer with the op's fields at top level. A confirmed op
   * (`CONFIRMED_ACTIONS`) nests them under `value` (PageProviders `runConfirmed`).
   */
  private async runNative(action: string, args: Record<string, unknown>): Promise<MachineActionResult | null> {
    return confirmedValue(
      await this.client!.call<NativeAnswer | null>(ACTION_RUN, {
        action,
        args,
      }),
    );
  }

  private async native(action: string, args: Record<string, unknown>): Promise<void> {
    if (!this.canChange()) return;
    try {
      await this.client!.call<ActionRunResult | null>(ACTION_RUN, {
        action,
        args,
      });
    } catch (error) {
      this.fail(action, error);
    }
  }

  /**
   * A reject: a plan refusal shows its sentence and "See plans"; an op the owner doesn't serve yet
   * shows "Not available yet"; else the error banner.
   */
  private fail(op: string, error: unknown): void {
    if (this.refused(error)) return;
    if (noImage(error))
      this.set({
        blocked: "no_snapshot_configured",
        refusal: undefined,
        error: undefined,
      });
    else if (isUnsupported(error)) this.markUnavailable(op);
    else this.set(failure(error));
  }

  /** Shows a plan refusal; false when `error` is none. */
  private refused(error: unknown): boolean {
    const refusal = planRefusal(error, this.state.plan?.upgrade_plan);
    if (refusal) this.set({ refusal, blocked: undefined });
    return !!refusal;
  }

  private markUnavailable(op: string): void {
    if (!this.state.unavailable.includes(op)) this.set({ unavailable: [...this.state.unavailable, op] });
  }

  private pushIntent(intent: PendingIntent): void {
    this.setPending([...this.state.pending, intent]);
  }

  private updateIntent(key: string, patch: Partial<PendingIntent>): void {
    const pending = this.state.pending.map((intent) => (intent.key === key ? { ...intent, ...patch } : intent));
    this.setPending(pending.filter((intent) => !settled(intent, this.state.machines, this.state.revision)));
  }

  private dropIntent(key: string): void {
    this.setPending(this.state.pending.filter((intent) => intent.key !== key));
  }

  private setPending(pending: PendingIntent[]): void {
    this.set({ pending, rows: visibleRows(this.state.machines, pending) });
  }

  private canChange(): boolean {
    return !!this.client && this.state.connection === "connected" && !!this.state.auth?.signedIn;
  }

  private key(): string {
    return this.options.newKey?.() ?? crypto.randomUUID();
  }

  /** `later`: listeners hear at the event frame (`eventFrame`), not now. */
  private set(patch: Partial<CloudState>, later = false): void {
    const wasDown = this.state.connection === "disconnected";
    this.state = { ...this.state, ...patch };
    // Any change into a lost link or failed page read is re-read on its own (`readAgainLater`);
    // one timer at a time, none after `stop`.
    const { connection } = this.state;
    if (
      (connection === "disconnected" || connection === "failed") &&
      this.client &&
      !this.halting &&
      this.restart === undefined &&
      this.listeners.size > 0
    ) {
      if (!this.state.recovering) this.state = { ...this.state, recovering: true };
      this.readAgainLater();
    }
    // A live page whose link dropped re-reads everything on its own, keeping what it shows (a failed
    // first read has its own `startLater`).
    if (!wasDown && this.state.connection === "disconnected" && this.started) this.reconnectLater();
    if (later) {
      this.owedDraw = true;
      return;
    }
    this.owedDraw = false;
    for (const listener of this.listeners) listener();
  }

  /**
   * Follows the host's `cmux.page.connection`: when the link is up again, a disconnected page
   * re-reads at once rather than at its next backoff step (up to CLOUD_RESTART_MAX_MS). A host
   * without the stream (older, the mock) leaves the backoff alone.
   */
  private async followLink(): Promise<void> {
    if (!this.client) return;
    const lifetime = this.linkLifetime;
    try {
      const stop = await subscribePageStreams(this.client, {
        onConnection: (connected) => {
          if (connected && lifetime === this.linkLifetime) this.relinkNow();
        },
      });
      if (lifetime !== this.linkLifetime) return stop();
      this.unwatchLink = stop;
    } catch {
      // The link is down now: the backoff reads again, and the next first listener subscribes again.
    }
  }

  /** Link is back: a disconnected page re-reads now, as Retry does, clearing nothing. */
  private relinkNow(): void {
    if (this.listeners.size === 0 || this.state.connection !== "disconnected") return;
    clearTimeout(this.restart);
    this.restart = undefined;
    if (this.started) this.stop();
    void this.start();
  }

  /**
   * The link dropped while live: after `startLater`'s backoff (1 s doubling to 10 s) the page
   * restarts as Retry does, clearing nothing. Any machine event meanwhile proves the link is back
   * and ends the wait (`onEvent`).
   */
  private reconnectLater(): void {
    if (this.restart) return;
    const delay = Math.min(CLOUD_RESTART_MAX_MS, CLOUD_RESTART_MIN_MS * 2 ** this.restartAttempts++);
    this.restart = setTimeout(() => {
      this.restart = undefined;
      if (this.listeners.size === 0 || this.state.connection !== "disconnected") return;
      const attempts = this.restartAttempts;
      this.stop();
      this.restartAttempts = attempts;
      void this.start();
    }, delay);
  }
}

function signedOutState(): Partial<CloudState> {
  return {
    machines: [],
    revision: 0,
    pending: [],
    rows: [],
    teams: [],
    plan: undefined,
    migration: undefined,
    paymentPastDue: undefined,
    usage: undefined,
    usageFailed: undefined,
    paymentOff: undefined,
    refusal: undefined,
    blocked: undefined,
    selection: undefined,
    detail: undefined,
    create: undefined,
    openWhenRunning: undefined,
    planFailed: undefined,
    error: undefined,
    loading: false,
    archives: [],
    retention: undefined,
  };
}

/** The host's answer to a native action; a confirmed op's fields sit under `value`. */
type NativeAnswer = MachineActionResult & { value?: unknown };

/** `{confirmed: true, value}` as the op's own fields beside `confirmed`; any other answer as it is. */
export function confirmedValue(answer: NativeAnswer | null): MachineActionResult | null {
  if (!answer || answer.confirmed !== true || answer.value === null || typeof answer.value !== "object") return answer;
  const { value, ...rest } = answer;
  return { ...rest, ...(value as Partial<MachineResult>) };
}

function revisionOf(result: unknown): number | undefined {
  const revision = (result as { revision?: unknown } | null)?.revision;
  return typeof revision === "number" ? revision : undefined;
}

/** No machine image yet (`cloud.no_snapshot_configured`): create and restore cannot run. */
function noImage(error: unknown): boolean {
  return isPageError(error) && error.code === CloudErrors.noSnapshotConfigured;
}

/** The plain sentence of a failure; the backend text stays in the error (`errorText`). */
const message = (error: unknown): string => userMessage(error);

function codeOf(error: unknown): string | undefined {
  return isPageError(error) ? error.code : undefined;
}

/**
 * A transport failure means the owner is unreachable: show disconnected. One alert at a time,
 * so an error banner replaces the no-image banner.
 */
export function failure(error: unknown, withMessage = true): Partial<CloudState> {
  if (connectionFailure(error) === "disconnected") {
    return {
      connection: "disconnected",
      error: message(error),
      errorCode: codeOf(error),
      blocked: undefined,
    };
  }
  return withMessage ? { error: message(error), errorCode: codeOf(error), blocked: undefined } : {};
}

/** Whether `next` carries other spending cap marks (`spend_cap_pause_at`, `paused_by`) than the mirror's copy. */
function capMarksChanged(machines: readonly CloudMachine[], next: CloudMachine): boolean {
  const before = machines.find((machine) => machine.id === next.id);
  return (
    (before?.spend_cap_pause_at ?? null) !== (next.spend_cap_pause_at ?? null) ||
    (before?.paused_by ?? null) !== (next.paused_by ?? null)
  );
}

/**
 * Runs `run` once, at the next animation frame or after 50 ms, whichever is first: a hidden page
 * gets no frames (WebKit) yet its events must settle. Returns its cancel.
 */
export function nextFrameOrSoon(run: () => void): () => void {
  let done = false;
  let frame: number | undefined;
  let stopVisibility: (() => void) | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const doc = typeof document === "undefined" ? undefined : document;
  const hidden = isPageHidden(doc);
  const cancel = () => {
    done = true;
    if (frame !== undefined) {
      globalThis.cancelAnimationFrame?.(frame);
      frame = undefined;
    }
    stopVisibility?.();
    stopVisibility = undefined;
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };
  function fire(): void {
    if (done) return;
    cancel();
    run();
  }
  if (!hidden && typeof globalThis.requestAnimationFrame === "function") {
    frame = globalThis.requestAnimationFrame(() => fire());
    if (doc && typeof doc.addEventListener === "function") {
      stopVisibility = onPageVisibilityChange((isHidden) => {
        if (isHidden) fire();
      }, doc);
    }
  }
  timer = setTimeout(() => fire(), hidden || frame === undefined ? 0 : 50);
  return cancel;
}
