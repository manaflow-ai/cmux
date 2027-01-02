// Launched by the test PTY in its disposable machine directory. Hold the real build inside
// onStart until the test observes zero viewers. A second invocation leaves a second line.
import { appendFileSync } from "node:fs";

const run = process.env.CLOUD_TS_TERM_ID!;
const result = await Bun.build({
  entrypoints: [run + ".ts"],
  target: "bun",
  plugins: [{
    name: "wait-for-disconnect",
    setup(builder) {
      builder.onStart(async () => {
        appendFileSync(run + ".effects", run + "\n");
        console.log(`1:${Bun.argv[2]}:${process.pid}:${run}`);
        const released = Bun.file(run + ".go");
        const deadline = performance.now() + 10_000;
        while (!(await released.exists())) {
          if (performance.now() > deadline) throw new Error("build was never released");
          await Bun.sleep(10);
        }
      });
    },
  }],
});
if (!result.success || result.outputs.length !== 1) throw new Error("expected one bundle");
const bytes = await result.outputs[0]!.arrayBuffer();
const sha256 = Bun.SHA256.hash(bytes, "hex");
await Bun.write(run + ".js", bytes);
await Bun.write(run + ".json", JSON.stringify({ run, pid: process.pid, sha256 }));
