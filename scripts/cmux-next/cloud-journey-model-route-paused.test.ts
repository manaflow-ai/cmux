import { describe, expect, test } from "bun:test";
import { ModelRoutePaused, modelRouteUnresolved } from "./cloud-journey";

describe("model route paused (gateway e2e base red)", () => {
  test("the probe's DNS failure for the masked route is the pause", () => {
    const out = "cmux inference setup: the machine's model call through the gateway answered HTTP 000\ncurl: (6) Could not resolve host: coderouter.cmux.internal\n";
    expect(modelRouteUnresolved(out)).toBe(true);
  });
  test("another host or another failure stays a failure", () => {
    expect(modelRouteUnresolved("curl: (6) Could not resolve host: api.example.com")).toBe(false);
    expect(modelRouteUnresolved("answered HTTP 502")).toBe(false);
  });
  test("the pause is its own error type", () => {
    expect(new ModelRoutePaused("x")).toBeInstanceOf(Error);
  });
});
