import { expect, test } from "bun:test";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { startStats } from "../server/control/src/start-stats.ts";

const t = (createdAt: number, marks: ThreadInfo["marks"]) => ({ id: `th${createdAt}`, createdAt, marks }) as ThreadInfo;

test("start stats group persisted marks by path, inside the window only", () => {
  const resumes = Array.from({ length: 20 }, (_, i) => t(1000 + i, { received: 0, path: "resume", machine_ready: (i + 1) * 50, first_text: 2000 + i }));
  const s = startStats(
    [
      ...resumes,
      t(1100, { received: 0, path: "pool", machine_ready: 12 }),
      t(1101, { received: 0, path: "resume", machine_ready: -1 }), // a bad mark is not counted, the start is
      t(1102, { received: 0 }), // no path yet (still placing): counted as a thread only
      t(10, { received: 0, path: "resume", machine_ready: 99999 }), // before the window
    ],
    500,
    5000,
  );
  expect(s.threads).toBe(23);
  expect(s.paths.resume!.starts).toBe(21);
  expect(s.paths.resume!.marks.machine_ready).toEqual({ n: 20, p50_ms: 500, p95_ms: 950, max_ms: 1000 });
  expect(s.paths.resume!.marks.first_text!.n).toBe(20);
  expect(s.paths.pool!.marks.machine_ready!.p95_ms).toBe(12);
  expect(s.paths.cold).toBeUndefined();
});
