import { expect, test } from "bun:test";
import { bgDoneNotice, bgDoneStarted } from "./bgDoneNotice";

const msg = (notice: Record<string, unknown>) => ({
  promptId: "bg-done-bg-773de95780c1",
  _meta: { provenance: { kind: "notice", bgTaskId: "bg-773de95780c1", bgTaskDescription: "build", notice } },
});

const summary = (notice: Record<string, unknown>) => {
  const done = bgDoneNotice(msg(notice));
  if (!done) throw new Error("no background finish");
  return (bgDoneStarted(done).cause as { summary: string; status: string }) ?? {};
};

// Leo, 2026-12-04: "Background task failed: bg-773de95780c1" for a task that exited 0; the warning
// came only from a pipe with no pipefail. Failed only for a nonzero exit; unverified otherwise.
test("an exit 0 a pipe may have hidden says finished, exit not verified, never failed", () => {
  const title =
    "Background command finished: build (exit 0; this command's exit may not be its own: last stage is echo)";
  for (const notice of [
    { severity: "warn", title, outcome: "unverified" },
    { severity: "warn", title },
  ]) {
    const cause = summary(notice);
    expect(cause.status).toBe("completed");
    expect(cause.summary).toBe("Background task finished, exit not verified: build");
  }
});

test("a nonzero exit says failed with its code; an exit 0 says finished", () => {
  const failed = summary({ severity: "warn", title: "Background command finished: build (exit 2)", outcome: "failed" });
  expect(failed.status).toBe("failed");
  expect(failed.summary).toContain("Background task failed: build");
  expect(failed.summary).toContain("2");
  const old = summary({ severity: "warn", title: "Background command finished: build (exit 2)" });
  expect(old.status).toBe("failed");
  const stopped = summary({ severity: "warn", title: "Background command stopped: build" });
  expect(stopped.status).toBe("failed");
  const ok = summary({ severity: "info", title: "Background command finished: build (exit 0)", outcome: "finished" });
  expect(ok).toMatchObject({ status: "completed", summary: "Background task finished: build" });
});
