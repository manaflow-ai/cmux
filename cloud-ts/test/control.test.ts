import { expect, test } from "bun:test";
import { compact } from "../server/control/src/db.ts";
import { start } from "../server/control/src/main.ts";
import { controlSuite } from "./control-suite.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The shared suite on the Bun runtime. The edge runtime runs the same suite from
// server/edge/test/edge.test.ts.
controlSuite("control plane on bun", async () => {
  const dataDir = tempDir("test-control");
  const app = await start({ port: 0, dataDir, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false });
  return {
    url: app.url,
    stop: () => {
      app.stop();
      removeDir(dataDir);
    },
  };
});

test("compact keeps the last seq of each merged run", () => {
  const out = compact([
    { seq: 1, ts: 0, ev: { t: "user", text: "q" } },
    { seq: 2, ts: 0, ev: { t: "text", text: "a" } },
    { seq: 3, ts: 0, ev: { t: "text", text: "b" } },
    { seq: 4, ts: 0, ev: { t: "tool", id: "x", title: "Read", status: "pending" } },
    { seq: 5, ts: 0, ev: { t: "tool", id: "x", title: "", status: "done" } },
  ]);
  expect(out.map((e) => e.seq)).toEqual([1, 3, 5]);
  expect(out[2]!.ev).toEqual({ t: "tool", id: "x", title: "Read", status: "done" });
});
