import { expect, mock, test } from "bun:test";

// A browser that sends Global Privacy Control (or Do Not Track) gets no
// website analytics: PostHog is never initialized there, so nothing is
// captured, stored, or linked to an account.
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
const previousNavigator = Object.getOwnPropertyDescriptor(globalThis, "navigator");
const emptyStorage = { getItem: () => null, setItem: () => undefined, removeItem: () => undefined };
const gpcNavigator = { globalPrivacyControl: true, doNotTrack: null };
target.window = {
  localStorage: emptyStorage,
  sessionStorage: emptyStorage,
  location: { hostname: "cmux.com" },
  navigator: gpcNavigator,
  addEventListener: () => undefined,
  removeEventListener: () => undefined,
  dispatchEvent: () => true,
};
Object.defineProperty(globalThis, "navigator", { value: gpcNavigator, configurable: true });
let client: typeof import("../app/lib/posthog-client");
try {
  client = await import("../app/lib/posthog-client");
} finally {
  target.window = previousWindow;
  if (previousNavigator) Object.defineProperty(globalThis, "navigator", previousNavigator);
  else delete (globalThis as { navigator?: unknown }).navigator;
}

test("Global Privacy Control keeps PostHog uninitialized", () => {
  expect(initOptions).toEqual([]);
  expect(client.analyticsDisabled).toBe(true);
});

test("Global Privacy Control and Do Not Track are both privacy signals", () => {
  const { browserSendsPrivacySignal } = client;
  expect(browserSendsPrivacySignal({ globalPrivacyControl: true }, {})).toBe(true);
  expect(browserSendsPrivacySignal({ doNotTrack: "1" }, {})).toBe(true);
  expect(browserSendsPrivacySignal({ doNotTrack: "yes" }, {})).toBe(true);
  expect(browserSendsPrivacySignal({ msDoNotTrack: "1" }, {})).toBe(true);
  expect(browserSendsPrivacySignal({}, { doNotTrack: "1" })).toBe(true);
  expect(browserSendsPrivacySignal({ globalPrivacyControl: false, doNotTrack: "0" }, {})).toBe(false);
  expect(browserSendsPrivacySignal({ doNotTrack: "unspecified" }, { doNotTrack: null })).toBe(false);
  expect(browserSendsPrivacySignal(undefined, undefined)).toBe(false);
});
