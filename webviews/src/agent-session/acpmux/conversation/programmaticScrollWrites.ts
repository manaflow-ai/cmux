export type ProgrammaticScrollWrite = {
  top: number;
  at: number;
  persistent: boolean;
};

export class ProgrammaticScrollWriteTracker {
  private readonly writes: ProgrammaticScrollWrite[] = [];

  clear(): void {
    this.writes.length = 0;
  }

  record(top: number, at: number, persistent = false): void {
    if (!Number.isFinite(top)) return;
    this.writes.push({ top, at, persistent });
    if (this.writes.length > 8) this.writes.splice(0, this.writes.length - 8);
  }

  find(top: number, now: number, grace: boolean, maxAge: number): number {
    for (let index = this.writes.length - 1; index >= 0; index -= 1) {
      const write = this.writes[index]!;
      if (Math.abs(top - write.top) <= 1.5 && (grace || write.persistent || now - write.at < maxAge)) {
        return index;
      }
    }
    return -1;
  }

  consumeThrough(index: number): void {
    if (index >= 0) this.writes.splice(0, index + 1);
  }
}
