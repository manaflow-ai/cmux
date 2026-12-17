// RFD 0207 (composer corner tokens): the composer's corner is Leo's 22, Instrument's corner.composer, read
// as --instrument-corner-composer in composerLook.css. The design scale's --ds-radius-composer (18) and
// layout grid's --grid-composer-radius (16 base) were duplicate names; this fails if either returns.
import { describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";

setDefaultTimeout(30_000);

const repo = path.resolve(import.meta.dir, "../..");
const ROOTS = [
  "webviews/src",
  "webviews/scripts",
  "examples",
  "schemas",
  "Packages/macOS/CmuxNext/Sources",
  "cmux-tui/crates/cmux-customize-recipes",
];
const GONE = ["--ds-radius-composer", "--grid-composer-radius", "radiusComposer", "namedRadii[name=composer]"];

describe("composer radius token", () => {
  test("the deleted 18 token stays deleted", () => {
    // git grep over the tracked tree: a CHANGELOG keeps its history.
    const args = ["grep", "-n", "-F", ...GONE.flatMap((name) => ["-e", name]), "--", ...ROOTS, ":!*CHANGELOG.md"];
    const run = Bun.spawnSync(["git", ...args], { cwd: repo });
    expect(run.exitCode).toBeLessThan(2); // 1 is no match; 128 is a git error, not a pass
    const found = run.stdout.toString().split("\n").filter(Boolean);
    expect(found).toEqual([]);
  });

  test("the shipped look's corner reads Instrument's corner.composer at 22", () => {
    const look = fs.readFileSync(path.join(repo, "webviews/src/agent-session/acpmux/composerLook.css"), "utf8");
    expect(look).toContain(
      "--acpmux-composer-radius: calc(var(--instrument-corner-composer, 22px) * var(--acpmux-density));",
    );
    const instrument = JSON.parse(fs.readFileSync(path.join(repo, "schemas/instrument/instrument.json"), "utf8"));
    const corner = instrument.tokens.find((token: { name: string }) => token.name === "corner.composer");
    expect(corner.today).toEqual({
      file: "webviews/src/agent-session/acpmux/composerLook.css",
      path: "--instrument-corner-composer",
      value: 22,
    });
  });
});
