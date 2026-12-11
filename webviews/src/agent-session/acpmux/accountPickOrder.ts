/// Serialize account mutations that touch the same chat or family default.
type AccountPick = { revision: number; result: Promise<boolean>; pending: boolean };

export class AccountPickOrder {
  private next = 0;
  private readonly latest = new Map<string, AccountPick>();

  revision(scope: string): number {
    return this.latest.get(scope)?.revision ?? 0;
  }

  settled(scope: string): Promise<void> | undefined {
    const pick = this.latest.get(scope);
    if (pick?.pending) return pick.result.then(() => undefined, () => undefined);
    return undefined;
  }

  enqueue(
    scope: string,
    run: () => Promise<boolean>,
    sharedScope?: string,
  ): { revision: number; result: Promise<boolean> } {
    // A chat pick also writes its family's default. Reserve both resources at intent time,
    // before any await, so a newer family pick cannot be overwritten by a late chat reply.
    const scopes = sharedScope && sharedScope !== scope ? [scope, sharedScope] : [scope];
    const previous = new Set(
      scopes.map((key) => this.latest.get(key)).filter((pick): pick is AccountPick => pick?.pending === true),
    );
    const result = previous.size
      ? Promise.all([...previous].map((pick) => pick.result.then(() => undefined, () => undefined))).then(run)
      : Promise.resolve().then(run);
    const pick = { revision: ++this.next, result, pending: true };
    for (const key of scopes) this.latest.set(key, pick);
    const settle = () => {
      pick.pending = false;
    };
    void result.then(settle, settle);
    return pick;
  }

  /// A fork requested during a pick waits for its outcome (and any newer pending pick
  /// of the same chat). A refused pick cannot silently fork on the old account.
  /// An already settled failure does not block a later, deliberate fork.
  async afterPending<T>(scope: string, run: () => Promise<T>, refused: () => Error): Promise<T> {
    let pick = this.latest.get(scope);
    if (!pick?.pending) return run();
    for (;;) {
      const accepted = await pick.result.catch(() => false);
      const latest = this.latest.get(scope);
      if (latest && latest !== pick) {
        pick = latest;
        continue;
      }
      if (!accepted) throw refused();
      return run();
    }
  }
}

/// Shared by picker and fork commands in this webview, including across picker remounts.
export const accountPickOrder = new AccountPickOrder();
