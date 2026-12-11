/// Serialize account mutations per scope; a fork can wait for the last pending pick.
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

  enqueue(scope: string, run: () => Promise<boolean>): { revision: number; result: Promise<boolean> } {
    const previous = this.latest.get(scope);
    const result = previous?.pending ? previous.result.then(run, run) : Promise.resolve().then(run);
    const pick = { revision: ++this.next, result, pending: true };
    this.latest.set(scope, pick);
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
