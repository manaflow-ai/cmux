// The onboarding page's store: the host's whole state (ops.ts), read once with `state` and then
// replaced by every `cmux.onboarding.changed`. Every gesture is one call; the host answers on the
// stream within a frame, so nothing here is optimistic.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { PageClient } from "../shared/pageClient";
import type { AccountRunParams, AccountRunResult } from "../shared/signIn/accountSignIn";
import { OPS, type OnboardingOps, type OnboardingState } from "./ops";

type GestureOp = Exclude<
  keyof OnboardingOps,
  "cmux.onboarding.state" | "cmux.onboarding.focused" | "cmux.onboarding.accounts.run"
>;

const SWALLOW = () => {};
const EMPTY_PARAMS: Record<string, never> = {};

export class OnboardingStore {
  private state: OnboardingState | null;
  private readonly listeners = new Set<() => void>();
  private unsubscribe: (() => void) | null = null;
  private stopFocusVisibility: (() => void) | null = null;
  private focusAttached = false;
  private stopped = false;
  /** Tells the host the page gained focus (back from a Sign In). */
  private readonly onFocus = (): void => {
    void this.client?.call(OPS.focused, EMPTY_PARAMS).catch(SWALLOW);
  };

  constructor(
    private readonly client: PageClient | null,
    initial: OnboardingState | null = null,
  ) {
    this.state = initial;
  }

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  getSnapshot = (): OnboardingState | null => this.state;

  /** Subscribes first, then reads: a change that lands before the read's answer is newer, so the
   * answer is dropped then. */
  async start(): Promise<void> {
    const client = this.client;
    if (!client) return;
    let changed = false;
    const unsubscribe = await client.subscribe<OnboardingState>(OPS.changed, (next) => {
      changed = true;
      this.set(next);
    });
    if (this.stopped) {
      unsubscribe();
      return;
    }
    this.unsubscribe = unsubscribe;
    this.startFocusWatch();
    try {
      const first = await client.call<OnboardingState>(OPS.state, {});
      if (!changed) this.set(first);
    } catch {
      // The host pushes the state on its next change; the page keeps its slots until then.
    }
  }

  private attachFocus(): void {
    if (this.focusAttached || typeof window === "undefined") return;
    this.focusAttached = true;
    window.addEventListener("focus", this.onFocus);
  }

  private detachFocus(): void {
    if (!this.focusAttached || typeof window === "undefined") return;
    this.focusAttached = false;
    window.removeEventListener("focus", this.onFocus);
  }

  private startFocusWatch(): void {
    if (typeof window === "undefined" || this.stopFocusVisibility) return;
    const doc = window.document;
    if (!isPageHidden(doc)) this.attachFocus();
    this.stopFocusVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) this.detachFocus();
      else this.attachFocus();
    }, doc);
  }

  stop(): void {
    this.stopped = true;
    this.stopFocusVisibility?.();
    this.stopFocusVisibility = null;
    this.detachFocus();
    this.unsubscribe?.();
    this.unsubscribe = null;
  }

  /** Told of each gesture before it is sent, with the state it was made on (the intro walk's Undo). */
  onGesture: ((op: GestureOp, before: OnboardingState | null) => void) | null = null;

  /** One gesture; its result comes back on the stream. */
  call<Op extends GestureOp>(op: Op, params: OnboardingOps[Op][0] = EMPTY_PARAMS as OnboardingOps[Op][0]): void {
    this.onGesture?.(op, this.state);
    void this.client?.call(op, params).catch(SWALLOW);
  }

  /** One in-place sign-in gesture (`cmux.onboarding.accounts.run`): the shared sign-in controller
   * (shared/signIn/useAccountSignIn.ts) reads the daemon's reply, so this one answers. A host
   * without the op rejects, and the controller shows that as a failed sign-in. */
  async runAccountSignIn(params: AccountRunParams): Promise<AccountRunResult> {
    if (!this.client) return { ok: false, error: { code: "cmux.onboarding.no_host" } };
    try {
      return {
        ok: true,
        value: await this.client.call<OnboardingOps["cmux.onboarding.accounts.run"][1]>(OPS.accountsRun, params),
      };
    } catch (error) {
      return { ok: false, error };
    }
  }

  /** The gallery and tests set a state directly. */
  set(next: OnboardingState): void {
    this.state = next;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    for (const listener of this.listeners) listener();
  }
}
