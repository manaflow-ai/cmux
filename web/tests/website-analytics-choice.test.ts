import { afterAll, expect, mock, test } from "bun:test";

// The privacy policy's switch turns website analytics off in this browser
// (the same stored refusal the earlier notice wrote) and back on.
const calls: string[] = [];
mock.module("posthog-js", () => ({
  default: {
    init: () => void calls.push("init"),
    capture: () => undefined,
    identify: () => undefined,
    reset: () => void calls.push("reset"),
    opt_out_capturing: () => void calls.push("opt_out_capturing"),
  },
}));

const stored = new Map<string, string>();
const storage = {
  getItem: (key: string) => stored.get(key) ?? null,
  setItem: (key: string, value: string) => void stored.set(key, value),
  removeItem: (key: string) => void stored.delete(key),
};
const target = globalThis as unknown as Record<string, unknown>;
const previousWindow = target.window;
afterAll(() => {
  target.window = previousWindow;
});
target.window = {
  localStorage: storage,
  sessionStorage: storage,
  location: { hostname: "cmux.com" },
  addEventListener: () => undefined,
  removeEventListener: () => undefined,
  dispatchEvent: () => true,
};
const client = await import("../app/lib/posthog-client");

test("analytics start on, the switch turns them off and stops PostHog", () => {
  expect(calls).toEqual(["init"]);
  expect(client.websiteAnalyticsState()).toBe("on");

  client.setWebsiteAnalyticsEnabled(false);

  expect(stored.get("cmux.analytics-consent")).toBe("denied");
  expect(calls).toEqual(["init", "opt_out_capturing", "reset"]);
  expect(client.websiteAnalyticsState()).toBe("off");
});

test("the switch turns analytics back on for the next page load", () => {
  client.setWebsiteAnalyticsEnabled(true);

  expect(stored.has("cmux.analytics-consent")).toBe(false);
  expect(client.websiteAnalyticsState()).toBe("on");
});
