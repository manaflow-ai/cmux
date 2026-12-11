import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const transcript = readFileSync(join(import.meta.dir, "VirtualTranscript.tsx"), "utf8");

test("an open transcript follows the Jump Up Settings switch", () => {
  expect(transcript).toContain('const jumpUpOn = useExperimentArm(jumpUpButton) === "on";');
  expect(transcript).toContain("const jumpUpEnabled = jumpButton && jumpUpOn;");
  expect(transcript).toContain("idle.open(sessionId, jumpUpEnabled);");
  expect(transcript).toContain("if (jumpUpEnabled) idle.sent(promptScan.current.found);");
  expect(transcript).not.toContain('const [jumpUpOn] = useState(() => experimentArm(jumpUpButton) === "on")');
});

test("Jump Up stays visible while Jump to latest is shown", () => {
  expect(transcript).toContain("const upShown = jumpUp && jumpUpShown(upOff, jumpBackHeld);");
  expect(transcript).not.toContain("const upShown = jumpUp && !latestShown");
});
