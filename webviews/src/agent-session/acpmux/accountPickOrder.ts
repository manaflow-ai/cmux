/// Serialize mutations of one picker scope; unrelated chats can proceed independently.
/// The revision also fences account-list replies started before a person's newer pick.
export class AccountPickOrder {
  private next = 0;
  private readonly tails = new Map<string, Promise<void>>();

  get revision(): number {
    return this.next;
  }

  settled(scope: string): Promise<void> | undefined {
    return this.tails.get(scope);
  }

  enqueue<T>(scope: string, run: () => Promise<T>): { revision: number; result: Promise<T> } {
    const revision = ++this.next;
    const previous = this.tails.get(scope);
    const result = previous ? previous.then(run) : Promise.resolve().then(run);
    const tail = result.then(
      () => undefined,
      () => undefined,
    );
    this.tails.set(scope, tail);
    void tail.then(() => {
      if (this.tails.get(scope) === tail) this.tails.delete(scope);
    });
    return { revision, result };
  }
}
