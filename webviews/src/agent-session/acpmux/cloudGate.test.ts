import { expect, test } from "bun:test";
import { cloudGate } from "./cloudGate";

const active = { state: "active", id: "next_pro", maxSize: null } as const;
const none = { state: "none", id: null, maxSize: null } as const;
const unknown = { state: "unknown", id: null, maxSize: null } as const;

test("Cloud opens only for a person the app has signed in", () => {
  expect(cloudGate(true, active)).toBe("open");
  expect(cloudGate(false, active)).toBe("signIn");
  // Not answered yet is not signed in: a pick signs in rather than choosing Cloud on a guess.
  expect(cloudGate(undefined, active)).toBe("signIn");
});

test("signed in with no plan, a pick opens the plans; an unread plan is left to the server", () => {
  expect(cloudGate(true, none)).toBe("plan");
  expect(cloudGate(true, unknown)).toBe("open");
  // Sign-in comes first: a signed-out person's plan is never asked about.
  expect(cloudGate(false, none)).toBe("signIn");
});
