import { describe, expect, it } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { benchPositionals, devRequested } from "../bench/support/benchPage";

/// `--dev` is a flag every bench accepts (bench/support/benchPage.ts). render-counts.bench.ts built its pane
/// through `servePane` but hard-coded `requireProductionReact(page, { dev: false })` and never passed `dev`
/// on, so `bun bench/render-counts.bench.ts --dev` still refused the page (cmux-ci, 2026-12-05). A bench
/// that serves the pane through `servePane` takes its `dev` from the flag in both places.
const bench = path.resolve(import.meta.dir, "..", "bench");
const read = (name: string) => fs.readFileSync(path.join(bench, name), "utf8");

describe("benches that serve the pane take --dev", () => {
  const servers = fs
    .readdirSync(bench)
    .filter((name) => /\.bench\.tsx?$/.test(name))
    .filter(
      (name) =>
        /from "\.\/composer-arms"/.test(read(name)) &&
        /\bservePane\(/.test(read(name)) &&
        // Only a bench that refuses a dev page can refuse `--dev`; the others never look at the React build.
        /\brequireProductionReact\(/.test(read(name)),
    );

  it("has benches to check", () => {
    expect(servers).toContain("render-counts.bench.ts");
  });

  it("never hard-codes dev: false against a pane it may serve as a dev server", () => {
    const hardCoded = servers.filter((name) => /requireProductionReact\([^)]*\bdev:\s*false\b/.test(read(name)));
    expect(hardCoded).toEqual([]);
  });

  it("passes the flag to servePane", () => {
    const dropped = servers.filter((name) => !/\bdev:\s*DEV\b/.test(read(name)));
    expect(dropped).toEqual([]);
  });
});

describe("--dev among positional arguments", () => {
  it("is a flag, not a count", () => {
    expect(devRequested(["300", "--dev"])).toBe(true);
    expect(devRequested(["300"])).toBe(false);
    expect(benchPositionals(["--dev", "300"])).toEqual(["300"]);
  });
});
