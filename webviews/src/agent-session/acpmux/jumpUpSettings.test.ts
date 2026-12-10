import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const transcript = readFileSync(join(import.meta.dir, "VirtualTranscript.tsx"), "utf8");

test("an open transcript follows the Jump Up Settings switch", () => {
  expect(transcript).toContain('const jumpUpOn = useExperimentArm(jumpUpButton) === "on";');
  expect(transcript).not.toContain("const [jumpUpOn] = useState(() => experimentArm(jumpUpButton) === \"on\")");
});
