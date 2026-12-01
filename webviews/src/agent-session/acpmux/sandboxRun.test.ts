import { expect, test } from "bun:test";
import { runSandbox } from "./sandboxRun";

// The Account menu's bound connection rides the Sandboxed send; none sends the legacy params (cmux#68566).
test("sandbox.run carries the selected connection only when there is one", async () => {
  const sent: Record<string, unknown>[] = [];
  const call = async (_method: string, params: Record<string, unknown>) => {
    sent.push(params);
    return null;
  };
  await runSandbox(call, "do it", "claude", "k-1", "personal-1");
  await runSandbox(call, "do it", undefined, "k-2");
  expect(sent).toEqual([
    { task: "do it", key: "k-1", agent: "claude", connection: "personal-1" },
    { task: "do it", key: "k-2" },
  ]);
});
