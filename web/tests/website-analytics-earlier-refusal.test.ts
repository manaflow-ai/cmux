import { expect, mock, test } from "bun:test";

// A browser that chose "No thanks" in the analytics notice the Site showed
// from 2026-11-24 keeps PostHog off: nothing is captured or stored for it.
const initOptions: Array<Record<string, unknown>> = [];
mock.module("posthog-js", () => ({
  default: {
    init: (_key: string, options: Record<string, unknown>) => void initOptions.push(options),
    capture: () => undefined,
    identify: () => undefined,
    reset: () => undefined,
  },
}));

const target = globalThis as unknown as Record<string, unknown>;
const previousWindow = target.window;
const stored = new Map([["cmux.analytics-consent", "denied"]]);
target.window = {
  localStorage: { getItem: (key: string) => stored.get(key) ?? null, setItem: () => undefined, removeItem: () => undefined },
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

test("an earlier No thanks keeps PostHog uninitialized", () => {
  expect(initOptions).toEqual([]);
});
