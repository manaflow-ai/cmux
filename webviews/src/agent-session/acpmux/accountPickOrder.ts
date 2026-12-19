/// Serialize account mutations that touch the same chat or family default.
type AccountPick = { revision: number; result: Promise<boolean>; pending: boolean; failedScope?: string };

type PickLocks = {
  request(name: string, run: () => Promise<boolean>): Promise<boolean>;
};

function paneLocks(): PickLocks | undefined {
  try {
    return typeof navigator === "undefined" ? undefined : navigator.locks;
  } catch {
    // A page without storage access still orders its own picks.
    return undefined;
  }
}

export class AccountPickOrder {
  private readonly locks: PickLocks | undefined;

  constructor(locks: PickLocks | undefined = paneLocks()) {
    this.locks = locks;
  }

  private next = 0;
  private readonly latest = new Map<string, AccountPick>();

  revision(scope: string): number {
    return this.latest.get(scope)?.revision ?? 0;
  }

  hasPending(scope: string): boolean {
    return this.latest.get(scope)?.pending === true;
  }

  settled(scope: string): Promise<void> | undefined {
    const pick = this.latest.get(scope);
    if (pick?.pending)
      return pick.result.then(
        () => undefined,
        () => undefined,
      );
    return undefined;
  }

  enqueue(
    scope: string,
    run: (defaultFailed: () => void) => Promise<boolean>,
    sharedScope?: string,
  ): { revision: number; result: Promise<boolean> } {
    // A chat pick also writes its family's default. Reserve both resources at intent time,
    // before any await, so a newer family pick cannot be overwritten by a late chat reply.
    const scopes = sharedScope && sharedScope !== scope ? [scope, sharedScope] : [scope];
    const previous = new Set(
      scopes.map((key) => this.latest.get(key)).filter((pick): pick is AccountPick => pick?.pending === true),
    );
    // A chat move can succeed while its dependent default write fails. Its fork
    // may proceed, but a waiting start that needs that default must stop.
    const choose = (): Promise<boolean> =>
      run(() => {
        if (sharedScope) pick.failedScope = sharedScope;
      });
    const whenReady = () =>
      previous.size
        ? Promise.all(
            [...previous].map((pick) =>
              pick.result.then(
                () => undefined,
                () => undefined,
              ),
            ),
          ).then(choose)
        : Promise.resolve().then(choose);
    // Other panes have their own module and maps. Reserve the family now,
    // before waiting on this pane's earlier picks, and hold it across both
    // the chat move and its default write. Never put chat or route IDs in a lock.
    const family = sharedScope ?? scope;
    const result = this.locks && family.startsWith("f:") ? this.withFamily(this.locks, family, whenReady) : whenReady();
    const pick: AccountPick = { revision: ++this.next, result, pending: true };
    for (const key of scopes) this.latest.set(key, pick);
    const settle = () => {
      pick.pending = false;
    };
    void result.then(settle, settle);
    return pick;
  }

  private async withFamily(locks: PickLocks, family: string, run: () => Promise<boolean>): Promise<boolean> {
    let entered = false;
    try {
      return await locks.request(`cmux.account-pick.${family}`, () => {
        entered = true;
        return run();
      });
    } catch (error) {
      // Fall back only if the host declined the lock. Never repeat a write
      // whose callback already ran, even if the browser lost its reply.
      if (entered) throw error;
      return run();
    }
  }

  /// A fork waits for pending account choices on its source and, for a retarget,
  /// the destination family. Recheck both keys after every wait; a newer pick may
  /// already have settled while the other key was pending.
  /// A refusal predating this fork does not block a later, deliberate action.
  async afterPending<T>(
    scope: string,
    run: () => Promise<T>,
    refused: () => Error,
    destinationScope?: string,
  ): Promise<T> {
    const scopes = destinationScope && destinationScope !== scope ? [scope, destinationScope] : [scope];
    const observed = new Map(scopes.map((key) => [key, this.latest.get(key)] as const));
    const waiting = new Map<string, AccountPick>();
    for (const [key, pick] of observed) {
      if (pick?.pending) waiting.set(key, pick);
    }
    if (!waiting.size) return run();
    for (;;) {
      const accepted = await Promise.all([...waiting.values()].map((pick) => pick.result.catch(() => false)));
      let changed = false;
      for (const key of scopes) {
        const latest = this.latest.get(key);
        if (latest && latest !== observed.get(key)) {
          observed.set(key, latest);
          waiting.set(key, latest);
          changed = true;
        }
      }
      if (changed) continue;
      if (accepted.some((ok) => !ok) || [...waiting].some(([key, pick]) => pick.failedScope === key)) throw refused();
      return run();
    }
  }
}

/// Shared by picker and fork commands in this webview, including across picker remounts.
export const accountPickOrder = new AccountPickOrder();
