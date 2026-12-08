import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

// Prod run 46220735571 (claude stub, `--home-chat reserved`): 27 passed and exit 0, but the reserved home chat's
// start branch never called journeyOnly, so listed, first exec, repo seed, exec conformance (Leo, 2026-11-26:
// "100% identical on prod"), cold create and the GitHub cells never ran and nothing said so.
const src = readFileSync(join(import.meta.dir, "cloud-journey.ts"), "utf8");

function between(start: string, end: string): string {
  const a = src.indexOf(start);
  expect(a).toBeGreaterThan(-1);
  const b = src.indexOf(end, a + start.length);
  expect(b).toBeGreaterThan(a);
  return src.slice(a, b);
}

describe("every chat start path runs the journey-only cells", () => {
  test("the reserved home chat branch calls journeyOnly after its chat", () => {
    const branch = between('} else if (homeChat === "reserved") {', '} else if (startVia === "app") {');
    expect(branch).toContain("await journeyOnly();");
    expect(branch.lastIndexOf("await journeyOnly();")).toBeGreaterThan(branch.lastIndexOf("await recordReservedMarker();"));
  });

  test("a start path that skipped it still runs it before the key probe", () => {
    const tail = between('} else if (startVia === "app") {', "where a provider key sits on the chat machine.");
    expect(tail.trimEnd().split("\n").slice(-6).join("\n")).toContain("await journeyOnly();");
  });

  test("journeyOnly runs once however many paths call it", () => {
    expect(between("const journeyOnly = async () => {", 'J.step("listed"')).toContain("if (journeyOnlyStarted) return;");
  });
});
