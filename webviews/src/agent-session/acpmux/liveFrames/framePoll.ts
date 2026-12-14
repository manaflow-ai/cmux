// The previous preview poll loop, extracted for deterministic tests.
export type FrameReader<T> = (sinceSeq: number) => Promise<{ frame?: T; seq: number }>;

export function createFramePoll<T>(read: FrameReader<T>, publish: (frame: T) => void) {
  let seq = 0;
  return {
    async pull(): Promise<void> {
      try {
        const next = await read(seq);
        seq = next.seq;
        if (next.frame !== undefined) publish(next.frame);
      } catch {
        // The next tick asks again.
      }
    },
    dispose() {},
  };
}
