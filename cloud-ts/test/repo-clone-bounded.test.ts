import { afterAll, expect, test } from "bun:test";
import { createServer, type Socket } from "node:net";
import { git } from "../apps/machine/src/ext/repo.ts";
import type { MachineInfo } from "@cloud-ts/protocol";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { FeatureCtx } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A clone must end. Two ways it did not: git on the machine waited on a remote that took the connection and never
// answered, and the control plane waited for a machine that was no longer linked (paused, lost) before its own
// timer for the question had even begun. Either way the start card read "Clone owner/repo" for good.

/** A provider whose machine never dials in (it was made and then paused or lost before its agent connected). */
class NeverDials extends LocalDriver {
  override async create() {
    return { providerId: "lm_never" };
  }
}

const dir = tempDir("repo-clone-bounded");
const open = new Set<Socket>();
const silent = createServer((s) => {
  open.add(s);
  s.on("error", () => {});
});
afterAll(() => {
  for (const s of open) s.destroy();
  silent.close();
  removeDir(dir);
});

test("git against a remote that never answers is stopped and says it timed out", async () => {
  await new Promise<void>((r) => silent.listen(0, "127.0.0.1", r));
  const port = (silent.address() as { port: number }).port;
  const t0 = performance.now();
  const r = await git(dir, dir, ["clone", "--", `http://127.0.0.1:${port}/acme/hangs.git`, `${dir}/hangs`], {}, 1500);
  expect(performance.now() - t0).toBeLessThan(8000);
  expect(r.code).not.toBe(0);
  expect(r.err).toContain("[timed out after 2 s]");
}, 30_000);

test("a question to a machine that is not linked fails when its time is up, not never", async () => {
  let ctx!: FeatureCtx;
  const app = await start({
    port: 0,
    dataDir: `${dir}/data`,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [{ name: "asks", init: (c) => void (ctx = c) }],
    driver: (dataDir: string) => new NeverDials(`${dataDir}/machines`),
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined },
  });
  try {
    const made = (await (await fetch(`${app.url}/v1/machines`, { method: "POST", body: "{}" })).json()) as { machine: MachineInfo };
    const id = made.machine.id;
    expect(app.control.isLinked(id)).toBe(false);
    const t0 = performance.now();
    const asked = ctx.requestMachine(id, "repo", "ensure", { url: "https://github.com/acme/app.git" }, 400);
    expect(asked).rejects.toThrow("repo/ensure timed out");
    await asked.catch(() => {});
    expect(performance.now() - t0).toBeLessThan(3000);
  } finally {
    app.stop();
  }
}, 60_000);
