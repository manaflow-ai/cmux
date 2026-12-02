import { expect, mock, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

// cmux.com runs PostHog for every visitor by default: no consent banner, no
// opt-in flag in storage, and posthog.init runs as soon as the client module
// loads in a browser.
const calls: string[] = [];
const initOptions: Array<Record<string, unknown>> = [];
mock.module("posthog-js", () => ({
  default: {
    init: (_key: string, options: Record<string, unknown>) => {
      calls.push("init");
      initOptions.push(options);
    },
    capture: () => undefined,
    identify: () => undefined,
    reset: () => undefined,
  },
}));

const target = globalThis as unknown as Record<string, unknown>;
const previousWindow = target.window;
const emptyStorage = { getItem: () => null, setItem: () => undefined, removeItem: () => undefined };
target.window = {
  localStorage: emptyStorage,
  sessionStorage: emptyStorage,
  location: { hostname: "cmux.com" },
  addEventListener: () => undefined,
  removeEventListener: () => undefined,
  dispatchEvent: () => true,
};
try {
  await import("../app/lib/posthog-client");
} finally {
  target.window = previousWindow;
}

const webRoot = fileURLToPath(new URL("..", import.meta.url));
const read = (path: string) => readFileSync(join(webRoot, path), "utf8");

test("PostHog initializes on page load with no stored consent flag", () => {
  expect(calls).toEqual(["init"]);
  expect(initOptions[0]?.opt_out_capturing_by_default).toBe(false);
});

test("the site renders no analytics consent banner or settings link", () => {
  expect(existsSync(join(webRoot, "app/[locale]/components/analytics-consent-banner.tsx"))).toBe(false);
  for (const file of ["app/[locale]/posthog.tsx", "app/[locale]/components/site-footer.tsx"]) {
    const source = read(file);
    expect(source).not.toContain("AnalyticsConsentBanner");
    expect(source).not.toContain("AnalyticsSettingsButton");
    expect(source).not.toContain("useAnalyticsConsent");
  }
  const en = JSON.parse(read("messages/en.json")) as Record<string, unknown>;
  expect(en.analyticsConsent).toBeUndefined();
});
