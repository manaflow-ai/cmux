// One preview source owns its sequence and its outstanding read.
export type FrameReader<T> = (sinceSeq: number) => Promise<{ frame?: T; seq: number }>;

export function createFramePoll<T>(read: FrameReader<T>, publish: (frame: T) => void) {
  let seq = 0;
  let active = true;
  let pending = false;
  return {
    async pull(): Promise<void> {
      if (!active || pending) return;
      pending = true;
      try {
        const next = await read(seq);
        if (!active) return;
        seq = next.seq;
        if (next.frame !== undefined) publish(next.frame);
      } catch {
        // The next tick asks again.
      } finally {
        pending = false;
      }
    },
    dispose() {
      active = false;
    },
  };
}
