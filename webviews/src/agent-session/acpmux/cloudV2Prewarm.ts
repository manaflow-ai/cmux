/// Cloud v2: a standby machine while the person opens or writes a Cloud draft, so the start that follows answers in
/// seconds. The first Cloud does the same (`cloudComposeReservation.ts`, the host's `cloud.reserve`); with Cloud v2
/// on, the machine is the bridge's to ask for (`cloud_prewarm <size>:<agent>`,
/// cloud-ts/apps/cmux-bridge/src/prewarm.ts), and the backend decides whether it makes one (and caps unused draft
/// standbys server-side so idle drafts never leak VMs).
///
/// A hint: nothing waits for it, nothing is shown for it, and a refusal is the start's to say. Only for a new
/// machine (a pick of one of the person's own machines needs none), and one target at most every
/// CLOUD_V2_PREWARM_EVERY_MS: the backend keeps a standby ten minutes and a repeat renews it.
///
/// Trigger hierarchy (`opened` < `focused` < `typed`):
/// - Opening or switching to a Cloud draft (`opened`) starts warming immediately before the person types.
/// - Focusing the composer (`focused`) or typing (`typed`) deduplicates against an in-flight or succeeded warm,
///   and retries right away if a lower-trigger attempt failed (e.g. `opened` ran on a fresh tab before any webview
///   click gesture existed). Repeated failures at the same trigger level are throttled by CLOUD_V2_PREWARM_RETRY_MS.

/// Half the backend's hold, so a draft still being written keeps its standby.
export const CLOUD_V2_PREWARM_EVERY_MS = 5 * 60_000;
/// After an ask that failed (the bridge not up yet, no gesture left): the same trigger may try again after this.
export const CLOUD_V2_PREWARM_RETRY_MS = 30_000;

/// How long the ask's hidden session is kept after the bridge answered: the bridge answers at once and only then
/// reads the backend's capabilities and posts the standby (sign-in token, two requests). Ended with the answer,
/// the session took the bridge's process with it and no standby was ever asked for.
export const CLOUD_V2_PREWARM_KEEP_MS = 20_000;

export type CloudV2PrewarmTarget = { size?: string; agent?: string };

export type CloudV2PrewarmPort = {
  /// Cloud v2 is on (`cloudV2On` of the catalog drawn now).
  on(): boolean;
  /// Asks the bridge `cloud_prewarm <value>`; settles when it answered, rejects when it could not be asked.
  ask(value: string): Promise<unknown>;
};

/// The option's value: `<size>:<agent>`, either part empty for the bridge's own default.
export function cloudV2PrewarmValue(target: CloudV2PrewarmTarget): string {
  return `${target.size ?? ""}:${target.agent ?? ""}`;
}

const TRIGGER_OPENED = 0;
const TRIGGER_FOCUSED = 1;
const TRIGGER_TYPED = 2;
type Trigger = typeof TRIGGER_OPENED | typeof TRIGGER_FOCUSED | typeof TRIGGER_TYPED;

export class CloudV2Prewarm {
  private last?: { value: string; at: number; pending: boolean; failed: boolean; trigger: Trigger };

  constructor(
    private readonly port: CloudV2PrewarmPort,
    private readonly now: () => number = Date.now,
  ) {}

  private warm(target: CloudV2PrewarmTarget, trigger: Trigger): void {
    if (!this.port.on()) return;
    const value = cloudV2PrewarmValue(target);
    const at = this.now();
    const last = this.last;
    if (last && last.value === value) {
      if (last.pending) return;
      if (!last.failed) {
        if (at - last.at < CLOUD_V2_PREWARM_EVERY_MS) return;
      } else if (trigger <= last.trigger && at - last.at < CLOUD_V2_PREWARM_RETRY_MS) {
        return;
      }
    }
    const attempt = { value, at, pending: true, failed: false, trigger };
    this.last = attempt;
    let asked: Promise<unknown>;
    try {
      asked = this.port.ask(value);
    } catch {
      asked = Promise.reject(new Error("")); // l10n-allow: never shown.
    }
    asked.then(
      () => {
        attempt.pending = false;
      },
      () => {
        attempt.pending = false;
        attempt.failed = true;
      },
    );
  }

  /// A visible Cloud draft opened, switched to Cloud, or changed its size/agent target: start warming right away.
  opened(target: CloudV2PrewarmTarget | false): void {
    if (target) this.warm(target, TRIGGER_OPENED);
  }

  /// The person focused/clicked the composer in a Cloud draft: warms immediately (and retries if `opened` had no gesture).
  focused(target: CloudV2PrewarmTarget | false): void {
    if (target) this.warm(target, TRIGGER_FOCUSED);
  }

  /// The person typed `text` in a Cloud draft that would start on a new machine of `target`.
  typed(text: string, target: CloudV2PrewarmTarget): void {
    if (!text.trim()) return;
    this.warm(target, TRIGGER_TYPED);
  }

  /// A key in the composer, whatever chat it shows: `target` is the Cloud draft's new machine, false when the
  /// composer is no Cloud draft (This Mac, a chat that has prompts, one of the person's own machines picked).
  drafted(text: string, target: CloudV2PrewarmTarget | false): void {
    if (target) this.typed(text, target);
  }

  /// The draft's start was sent (its standby is taken): the next draft asks for its own.
  sent(): void {
    this.last = undefined;
  }
}
