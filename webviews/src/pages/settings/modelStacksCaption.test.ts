import { expect, test } from "bun:test";
import { connectionMethodLabel } from "./components/modelStacks";
import type { ModelConnection } from "./ops";

const native = (provider: string): ModelConnection =>
  ({
    id: `${provider}-login`,
    kind: "native-login",
    provider,
    families: [provider],
    label: provider,
    email: "ada@example.com",
    plan: null,
    signedIn: true,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  }) as unknown as ModelConnection;

// A Google sign-in names its account, not a plan it does not have ("Antigravity · Subscription").
test("a Google CLI sign-in is captioned Google account, other native sign-ins Subscription", () => {
  expect(connectionMethodLabel(native("antigravity"))).toBe("Google account");
  expect(connectionMethodLabel(native("gemini"))).toBe("Google account");
  expect(connectionMethodLabel(native("cursor"))).toBe("Subscription");
  expect(connectionMethodLabel(native("antigravity"), "Google AI Pro")).toBe("Google AI Pro");
});
