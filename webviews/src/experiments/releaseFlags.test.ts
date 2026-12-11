import { afterEach, expect, test } from "bun:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { releaseFlagOn, useReleaseFlag } from "./releaseFlags";
import { setExperimentSwitches } from "./switches";

afterEach(() => setExperimentSwitches({}));

test("a release flag the host leaves out is shown, so a page without a host draws everything", () => {
  expect(releaseFlagOn("cloudRelease")).toBe(true);
  expect(releaseFlagOn("particleInferenceRelease")).toBe(true);
  expect(releaseFlagOn("pricingRelease")).toBe(true);
});

test("only an explicit false hides", () => {
  setExperimentSwitches({ cloudRelease: false, particleInferenceRelease: true });
  expect(releaseFlagOn("cloudRelease")).toBe(false);
  expect(releaseFlagOn("particleInferenceRelease")).toBe(true);
  expect(releaseFlagOn("pricingRelease")).toBe(true);
});

test("the hook reads the flag as it is now", () => {
  const Probe = () => createElement("i", null, useReleaseFlag("pricingRelease") ? "on" : "off");
  expect(renderToStaticMarkup(createElement(Probe))).toBe("<i>on</i>");
  setExperimentSwitches({ pricingRelease: false });
  expect(renderToStaticMarkup(createElement(Probe))).toBe("<i>off</i>");
});
