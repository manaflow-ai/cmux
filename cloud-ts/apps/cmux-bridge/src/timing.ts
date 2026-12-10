// Where a start's time goes on this computer, for whoever measures it: with CMUX_CLOUD_V2_TIMING=1 the bridge
// writes one line per step to stderr, `cv2-timing <ms since the process started> <step> [+<ms the step took>]`.
// A step is named, never its values: no token, path or prompt is written.

export type Timing = {
  /** `step` happened now. */
  mark(step: string): void;
  /** Runs `work` and says how long `step` took, whether it answered or failed. */
  span<T>(step: string, work: () => Promise<T>): Promise<T>;
};

const OFF: Timing = { mark() {}, span: (_step, work) => work() };

export function timing(env: Record<string, string | undefined> = process.env, write: (line: string) => void = (line) => void process.stderr.write(line)): Timing {
  const on = env.CMUX_CLOUD_V2_TIMING;
  if (!on || on === "0" || on === "off") return OFF;
  const at = () => Math.round(performance.now());
  const safe = (step: string) => step.replace(/[^\w./:-]/g, "_").slice(0, 80);
  return {
    mark: (step) => write(`cv2-timing ${at()} ${safe(step)}\n`),
    async span(step, work) {
      const t0 = performance.now();
      try {
        return await work();
      } finally {
        write(`cv2-timing ${at()} ${safe(step)} +${Math.round(performance.now() - t0)}\n`);
      }
    },
  };
}
