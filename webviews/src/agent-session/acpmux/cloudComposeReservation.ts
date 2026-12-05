import type { SwitchClock } from "./harnessSwitch";
import { RELEASE_AFTER_MS } from "./newChatPrewarm";

/// How long a Send waits for its compose reservation before starting without it. The reserve is a
/// speculative warm the platform may hold up to 120 s (Rust call; 125 s for the process), and a longer wait
/// left the composer locked showing nothing (Leo, 2026-11-09: "it seems like it's not actually properly starting").
export const RESERVATION_SEND_WAIT_MS = 3000;

type Native = (method: string, params: Record<string, unknown>) => Promise<unknown>;
type Attempt = {
  key: string;
  ready: Promise<boolean>;
  transferred: boolean;
  abandoned: boolean;
  released: boolean;
  /// When the last `cloud.reserve` for this key went out (first, renewal or retry).
  reservedAt: number;
  /// The last intent (Cloud picked, a character typed) this compose saw.
  intentAt: number;
  /// Consecutive failed reserves for this key (none: the last one answered or is out).
  failures: number;
  /// The last reserve was refused as over for good (ENDED_CODES); the next intent uses a new key.
  ended?: boolean;
  /// Start key of the Send this reservation went with. The platform binds it to that key
  /// (cmux-platform `Leases.bindReservation`) and refuses any other with 409 `reservation.bound`, even after a failed start.
  sentWith?: string;
  /// The empty local chat this Send would replace (App.tsx `emptyLocalChat`), named on each reserve.
  replacesChat?: string;
  /// An abandoned compose's release, settled: the next compose reserves only after it, since the native pane
  /// owns one key at a time.
  gone?: Promise<void>;
  /// The one `cloud.releaseReservation` for this key, once sent.
  releasing?: Promise<void>;
  /// Leased at the composer's open (`opened`) with no intent yet: reserves say `atOpen`, which the native pane
  /// takes without a gesture once per shown New Tab page (Swift AgentPaneModel `takeCloudOpenLease`).
  /// The first intent (`selected`) makes it an ordinary compose.
  atOpen?: boolean;
  /// Reserved for Auto (AutoCloud) on the New Tab page, not a Cloud pick: Auto may still run the chat locally at
  /// Send, which gives the machine back (`abandon`). Reserves say `auto` for the host's log
  /// (Leo, 2026-11-25: "the new tab page. so when you select cloud/autocloud. that's when it can start.").
  auto?: boolean;
  /// The last prep intent sent for this key (JSON of a CloudPrepIntent), so an unchanged one goes once.
  prepared?: string;
};

/// What a compose's Send would start with on Cloud, sent ahead of the Send as `cloud.prepareCompose` once the
/// compose's machine is reserved: the host copies the folder onto that machine and warms its agent there, so the
/// Send only re-checks the copy and takes the warm agent (Austin, 2026-12-04: "we can prewarm and pre project the
/// cloud machine when the user selects the folder or repo and cloud so that before they send off the prompt we have
/// something warm"). Only a Mac folder: no folder is the machine's own home (already warmed at reserve), and a
/// GitHub repository is cloned at Send.
export type CloudPrepIntent = {
  cwd: string;
  harness?: string;
  model?: string;
  mode?: string;
  effort?: string;
  account?: string;
};

/// The prep intent of a Send's start fields (PaneComposer.tsx `cloudStartFields`); none when there is nothing to
/// prepare ahead of the Send.
export function cloudPrepIntent(fields: {
  folder: { cwd: string } | { home: true };
  agent: { harness?: string; model?: string; mode?: string; effort?: string; account?: string };
}): CloudPrepIntent | undefined {
  if (!("cwd" in fields.folder)) return undefined;
  const cwd = fields.folder.cwd;
  if (!cwd.startsWith("/")) return undefined;
  const { harness, model, mode, effort, account } = fields.agent;
  return {
    cwd,
    ...(harness ? { harness } : {}),
    ...(model ? { model } : {}),
    ...(mode ? { mode } : {}),
    ...(effort ? { effort } : {}),
    ...(account ? { account } : {}),
  };
}

/// While the person still means to send, the same key is re-reserved at most this often: the platform renews
/// its hold (cmux-platform RESERVATION_HOLD_MS), so a long-typed prompt still finds its machine ready
/// (Leo, 2026-11-09: "pre-setting up stuff as a user selected cloud and was starting to type ... at
/// least frontload the stuff that we can check earlier").
export const RESERVATION_RENEW_MS = 60_000;
/// A failed reserve (e.g. a page-made Cloud pick with no gesture or open lease; platform unavailable) is retried
/// on the next intent with the same key (a new one if ENDED_CODES), after this gap doubled per consecutive
/// failure, up to RESERVATION_RENEW_MS.
export const RESERVATION_RETRY_MS = 2_000;
/// No intent for this long and nothing sent: the compose releases its machine. The platform's hold ends at
/// the same bound (RESERVATION_HOLD_MS), so a page that vanished costs no more.
export const RESERVATION_IDLE_RELEASE_MS = 10 * 60_000;

/// Platform refusals meaning the key is over for good: hold expired unbound, or released (cmux-tui
/// reservations.rs `unbound` reads the same two). Seen 2026-11-19 on a dev build: first reserve ended
/// `unavailable` after 137 s, the hold ran out, and every retry got `reservation.terminal`.
const ENDED_CODES: ReadonlySet<unknown> = new Set(["reservation.terminal", "reservation.expired"]);

function keyEnded(error: unknown): boolean {
  return typeof error === "object" && error !== null && ENDED_CODES.has((error as { code?: unknown }).code);
}

/// One speculative machine per compose. The platform owns expiry; the page renews the hold only on intent and
/// releases after RESERVATION_IDLE_RELEASE_MS without one. Leaving Cloud or clearing the prompt releases sooner.
/// Send takes ownership before the host can close the page; retries keep the key until ENDED_CODES.
export class CloudComposeReservation {
  private attempt?: Attempt;
  private cancelRelease?: () => void;
  private cancelIdle?: () => void;
  /// What the compose's Send would start with now (`prepare`); sent for each reserved key until it changes.
  private intent?: CloudPrepIntent;

  /// The compose's Send as it would go now (none: nothing to prepare). Sent as `cloud.prepareCompose` once the
  /// current key's reserve answered, and again whenever it changes; an unchanged intent goes once per key. Never
  /// a reserve of its own: without a reserved machine there is nothing to prepare.
  prepare(intent: CloudPrepIntent | undefined): void {
    this.intent = intent;
    this.sendPrep();
  }

  private sendPrep(): void {
    const attempt = this.attempt;
    const intent = this.intent;
    if (!attempt || !intent || attempt.transferred || attempt.abandoned || attempt.released) return;
    const text = JSON.stringify(intent);
    if (attempt.prepared === text) return;
    attempt.prepared = text;
    const forget = () => {
      if (attempt.prepared === text) attempt.prepared = undefined;
    };
    void attempt.ready.then((ready) => {
      // A failed reserve holds no machine; the next answered reserve sends the intent (`reserve`).
      if (!ready) return forget();
      if (this.attempt !== attempt || attempt.abandoned || attempt.prepared !== text) return;
      // A Send that took the key meanwhile still gains: the host adopts a prep for the folder it starts with.
      return this.call("cloud.prepareCompose", { composeKey: attempt.key, ...intent }).then(() => undefined, forget);
    });
  }

  constructor(
    private readonly call: Native,
    private readonly clock: SwitchClock,
    private readonly newKey: () => string = () => crypto.randomUUID(),
  ) {}

  /// Composer opened with Cloud already the target (remembered pick, or New Tab on a Cloud pane): lease the
  /// machine now (Leo, 2026-11-25: "we can assist in the startup locally too"). The idle release
  /// (RESERVATION_IDLE_RELEASE_MS) returns it if nobody types. An existing reservation keeps its key; a refused
  /// open lease (hidden spare page) retries on the next open. `auto`: opened with Auto picked, not Cloud.
  opened(replacesChat?: string, auto = false): void {
    const live = this.attempt;
    if (live && !live.abandoned && !live.released && !live.ended) {
      if (live.atOpen && live.failures && live.replacesChat === replacesChat) this.reserve(live, live.ready);
      if (live.replacesChat === replacesChat) return;
    }
    this.selected(replacesChat, true, auto);
  }

  /// `replacesChat`: the empty local chat the Send would replace (the host reserves for a pane with a chat only
  /// while it shows that chat); none: no chat. Another chat's compose releases its machine.
  /// `atOpen`: called by `opened`, not an intent. `auto`: Auto (AutoCloud) is the pick; later intents keep the key.
  selected(replacesChat?: string, atOpen = false, auto = false): void {
    this.stopRelease();
    const now = this.clock.now();
    const before = this.attempt;
    let after: Promise<unknown> = Promise.resolve();
    if (before && !before.transferred && !before.abandoned && before.replacesChat !== replacesChat) {
      this.abandon();
      after = before.gone ?? after;
    }
    const live = this.attempt;
    let failures = 0;
    if (live && !live.abandoned && !live.released) {
      live.intentAt = now;
      if (!atOpen) live.atOpen = undefined;
      // Renew or retry with the same key: idempotent at the platform, never a second machine.
      const gap = live.failures
        ? Math.min(RESERVATION_RENEW_MS, RESERVATION_RETRY_MS * 2 ** (live.failures - 1))
        : RESERVATION_RENEW_MS;
      const due = !live.transferred && now - live.reservedAt >= gap;
      if (!due || !live.ended) {
        if (due) this.reserve(live, live.ready);
        return;
      }
      // Key is over at the platform (nothing to release): take a new one after any old-key reserve still out
      // (native takes one key at a time), keeping the failure count so failing new keys stay spaced.
      failures = live.failures;
      after = live.ready;
    }
    this.attempt = undefined;
    const attempt: Attempt = {
      key: this.newKey(),
      ready: Promise.resolve(false),
      transferred: false,
      abandoned: false,
      released: false,
      reservedAt: now,
      intentAt: now,
      failures,
      ...(replacesChat ? { replacesChat } : {}),
      ...(atOpen ? { atOpen } : {}),
      ...(auto ? { auto } : {}),
    };
    this.attempt = attempt;
    this.reserve(attempt, after);
    this.watchIdle(attempt, RESERVATION_IDLE_RELEASE_MS);
  }

  /// One `cloud.reserve` for `attempt`'s key, after `after` (the prior call for that key) settled, so native sees
  /// one at a time. `ready` is this call's answer: a failed renewal leaves native not owning the key, so Send must not name it.
  private reserve(attempt: Attempt, after: Promise<unknown>): void {
    attempt.reservedAt = this.clock.now();
    attempt.ready = after
      .then(() =>
        this.call("cloud.reserve", {
          composeKey: attempt.key,
          ...(attempt.replacesChat ? { replacesChat: attempt.replacesChat } : {}),
          ...(attempt.atOpen ? { atOpen: true } : {}),
          ...(attempt.auto ? { auto: true } : {}),
        }),
      )
      .then(
        () => {
          attempt.ended = false;
          return true;
        },
        (error) => {
          attempt.ended = keyEnded(error);
          return false;
        },
      )
      .then((ready) => {
        attempt.failures = ready ? 0 : attempt.failures + 1;
        // A close/switch can race the allocation: release after it settles, or a late create lands after the
        // page's DELETE and leaks until expiry.
        if (attempt.abandoned && !attempt.transferred) void this.release(attempt);
        // The machine is held now: the Send's folder and agent get ready on it (`prepare`).
        if (ready && this.attempt === attempt) queueMicrotask(() => this.sendPrep());
        return ready;
      });
  }

  /// Releases `attempt` once RESERVATION_IDLE_RELEASE_MS passed since its last intent with no Send.
  /// One timer per compose, re-armed only when it fires, so keystrokes schedule nothing.
  private watchIdle(attempt: Attempt, ms: number): void {
    this.stopIdle();
    this.cancelIdle = this.clock.schedule(() => {
      this.cancelIdle = undefined;
      if (this.attempt !== attempt || attempt.transferred || attempt.abandoned) return;
      const left = attempt.intentAt + RESERVATION_IDLE_RELEASE_MS - this.clock.now();
      if (left > 0) this.watchIdle(attempt, left);
      else this.abandon();
    }, ms);
  }

  typed(text: string, replacesChat?: string): void {
    if (text.trim()) {
      this.selected(replacesChat);
    } else if (this.attempt && !this.attempt.transferred && !this.cancelRelease) {
      this.cancelRelease = this.clock.schedule(() => {
        this.cancelRelease = undefined;
        this.abandon();
      }, RELEASE_AFTER_MS);
    }
  }

  /// Only for an accepted Send. The caller awaits ready() before asking the host to bind, so an immediate
  /// Return cannot race an in-flight allocation.
  ///
  /// `sendKey` is the Send's start key (`cloudStartKeys`). A reservation goes with one Send: a retry (same key)
  /// gets it again; a different Send after a failure goes without it and creates its own machine, since the
  /// platform would refuse `reservation.bound`.
  handoff(environment?: string, sendKey?: string): string | undefined {
    this.stopRelease();
    this.stopIdle();
    // This compose warmed the default image: a later environment pick takes the ordinary configured create
    // path, not a machine from another image.
    if (environment) {
      this.abandon();
      return undefined;
    }
    const attempt = this.attempt;
    if (!attempt || attempt.abandoned) return undefined;
    if (attempt.transferred && attempt.sentWith !== undefined && attempt.sentWith !== sendKey) return undefined;
    attempt.transferred = true;
    attempt.sentWith ??= sendKey;
    return attempt.key;
  }

  async ready(key: string): Promise<boolean> {
    const attempt = this.attempt;
    return attempt?.key === key ? attempt.ready : false;
  }

  /// The handed-off reservation's answer for a Send, or false after `waitMs`. A later answer is released when it
  /// settles (never earlier: a DELETE before its create leaks the machine until expiry) and never handed off.
  async readyForSend(key: string, waitMs: number = RESERVATION_SEND_WAIT_MS): Promise<boolean> {
    const attempt = this.attempt;
    if (attempt?.key !== key || attempt.abandoned) return false;
    let cancel: (() => void) | undefined;
    const late = new Promise<"late">((resolve) => {
      cancel = this.clock.schedule(() => resolve("late"), waitMs);
    });
    const answer = await Promise.race([attempt.ready, late]);
    cancel?.();
    if (answer !== "late") return answer;
    attempt.transferred = false;
    attempt.abandoned = true;
    void attempt.ready.then(() => this.release(attempt));
    return false;
  }

  /// The Send that took reservation `key` was refused before the host bound it (`cloud_folder_too_big`):
  /// nothing will claim it, so it is released now; the next Send starts cold or a new compose reserves.
  returned(key: string): void {
    const attempt = this.attempt;
    if (attempt?.key !== key || !attempt.transferred) return;
    attempt.transferred = false;
    attempt.abandoned = true;
    void attempt.ready.then(() => this.release(attempt));
  }

  abandon(): void {
    this.stopRelease();
    this.stopIdle();
    const attempt = this.attempt;
    if (!attempt || attempt.transferred || attempt.abandoned) return;
    attempt.abandoned = true;
    attempt.gone = attempt.ready.then(() => this.release(attempt));
  }

  reset(): void {
    this.abandon();
    this.attempt = undefined;
  }

  private stopRelease(): void {
    this.cancelRelease?.();
    this.cancelRelease = undefined;
  }

  private stopIdle(): void {
    this.cancelIdle?.();
    this.cancelIdle = undefined;
  }

  private release(attempt: Attempt): Promise<void> {
    if (attempt.releasing) return attempt.releasing;
    attempt.released = true;
    attempt.releasing = this.call("cloud.releaseReservation", { composeKey: attempt.key }).then(
      () => undefined,
      () => undefined,
    );
    return attempt.releasing;
  }
}

/// Keeps oneCloudStart's pending-send guard while awaiting the speculative request. A failed or slow prewarm
/// falls back to the ordinary Send, held at most RESERVATION_SEND_WAIT_MS.
export function reservedCloudCall(
  call: Native,
  reservation: CloudComposeReservation,
): (method: string, params?: Record<string, unknown>) => Promise<unknown> {
  return async (method, params = {}) => {
    const reservationKey = params.reservationKey;
    if (method === "cloud.startChat" && typeof reservationKey === "string" && typeof params.key === "string") {
      // Take the Send gesture before waiting for the lease, so native's hand-off redeems this ticket after a slow
      // reserve instead of consuming the 30-second live gesture at the end.
      const ticket = await call("transport.gesture", {
        intent: { method: "cloud.startChat", params: { key: params.key } },
      })
        .then((reply) => (reply as { ticket?: unknown } | undefined)?.ticket)
        .catch(() => undefined);
      // A reserve slower than RESERVATION_SEND_WAIT_MS goes as an ordinary Send; the late reservation is
      // released (readyForSend).
      if (!(await reservation.readyForSend(reservationKey))) {
        const { reservationKey: _reservationKey, gestureTicket: _gestureTicket, ...ordinary } = params;
        // The gesture was already consumed for this ticket: keep it on the ordinary fallback so native hand-off
        // doesn't run a second gesture check (gesture_required).
        return call(method, {
          ...ordinary,
          ...(typeof ticket === "string" ? { gestureTicket: ticket } : {}),
        });
      }
      return call(method, {
        ...params,
        ...(typeof ticket === "string" ? { gestureTicket: ticket } : {}),
      });
    }
    return call(method, params);
  };
}
