// bench/browsers.ts starts every bench's renderers with the V8 flags cmux's Chromium ships (SHIPPED_JS_FLAGS,
// matching CEFSwitches.swift). Chromium reads only the last `--js-flags`, so they must join a bench's own one.
import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { SHIPPED_JS_FLAGS, benchJsFlags, withShippedJsFlags } from "../bench/browsers";

const jsFlags = (args: string[] | undefined) => (args ?? []).filter((arg) => arg.startsWith("--js-flags="));

describe("withShippedJsFlags", () => {
  test("a launch with no args gets the shipped flags", () => {
    expect(withShippedJsFlags(undefined, ["--min-semi-space-size=32"]).args).toEqual([
      "--js-flags=--min-semi-space-size=32",
    ]);
    expect(withShippedJsFlags({ headless: true }, ["--min-semi-space-size=32"])).toEqual({
      headless: true,
      args: ["--js-flags=--min-semi-space-size=32"],
    });
    expect(withShippedJsFlags(undefined).args).toEqual(
      SHIPPED_JS_FLAGS.length ? [`--js-flags=${SHIPPED_JS_FLAGS.join(" ")}`] : [],
    );
  });

  test("a bench's own --js-flags keeps its flags and gains the shipped ones, in one argument", () => {
    const out = withShippedJsFlags({ args: ["--process-per-site", "--js-flags=--expose-gc"] }, [
      "--min-semi-space-size=32",
    ]);
    expect(out.args).toEqual(["--process-per-site", "--js-flags=--expose-gc --min-semi-space-size=32"]);
    expect(jsFlags(out.args)).toHaveLength(1);
  });

  test("two --js-flags arguments become one", () => {
    const out = withShippedJsFlags({ args: ["--js-flags=--expose-gc", "--js-flags=--trace-gc"] }, [
      "--min-semi-space-size=32",
    ]);
    expect(out.args).toEqual(["--js-flags=--expose-gc --trace-gc --min-semi-space-size=32"]);
  });

  test("a bench that sets its own young generation keeps its value", () => {
    const out = withShippedJsFlags({ args: ["--js-flags=--min-semi-space-size=8"] }, ["--min-semi-space-size=32"]);
    expect(out.args).toEqual(["--js-flags=--min-semi-space-size=8"]);
  });

  test("the shipped flags match the app's CEF switches", () => {
    const swift = fs.readFileSync(
      path.resolve(import.meta.dir, "../../Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/CEFSwitches.swift"),
      "utf8",
    );
    const shipped = /"js-flags=([^"]*)"/.exec(swift)?.[1];
    expect(shipped ? shipped.split(/\s+/).filter(Boolean) : []).toEqual(SHIPPED_JS_FLAGS);
  });
});

describe("benchJsFlags", () => {
  test("BENCH_JS_FLAGS adds to the shipped flags, and stands alone with them off", () => {
    expect(benchJsFlags({})).toEqual(SHIPPED_JS_FLAGS);
    expect(benchJsFlags({ BENCH_JS_FLAGS: " --max-inlined-bytecode-size=0  --no-turbo-inlining " })).toEqual([
      ...SHIPPED_JS_FLAGS,
      "--max-inlined-bytecode-size=0",
      "--no-turbo-inlining",
    ]);
    expect(benchJsFlags({ BENCH_SHIPPED_JS_FLAGS: "0", BENCH_JS_FLAGS: "--no-turbo-inlining" })).toEqual([
      "--no-turbo-inlining",
    ]);
    expect(benchJsFlags({ BENCH_SHIPPED_JS_FLAGS: "0" })).toEqual([]);
  });
});
