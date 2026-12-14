// l10n-allow-file: test fixtures.
import { expect, test } from "bun:test";
import { extraConfigOptions } from "./agentOptions";

const select = (id: string, category: string, values: string[]) => ({
  id,
  name: id,
  category,
  type: "select",
  currentValue: values[0]!,
  options: values.map((value) => ({ value, name: value })),
});

// What a Cloud v2 chat's session reported once its machine's Claude adaptor was up (cloud-v2-v15, 2026-12-05).
const reported = [
  select("effort", "thought_level", ["default", "low", "medium", "high"]),
  select("fast", "speed", ["off", "on"]),
  select("ultracode", "model_config", ["on", "off"]),
  select("cloud_machine_size", "cloud", ["sm", "md", "lg"]),
  select("agent", "other", ["default", "fable-judge", "visual-review"]),
];
reported[1]!.name = "Fast mode";

test("a Cloud v2 chat draws no chip for the machine adaptor's agent option, as Claude Code on this Mac has none", () => {
  const options = extraConfigOptions({ harness: "cloud-v2", configOptions: reported } as never);
  expect(options.map((option) => option.id)).toEqual([]);
});

test("another harness's own agent option is still listed", () => {
  const options = extraConfigOptions({ harness: "custom", configOptions: reported } as never);
  expect(options.map((option) => option.id)).toEqual(["cloud_machine_size", "agent"]);
});
