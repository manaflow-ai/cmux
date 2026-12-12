// Settings > Models offered a sign-in the daemon always refuses: GitHub Copilot's device code ("This
// subscription cannot be connected here"). The form showed, and its Connect failed every time. A
// stack and the Connect picker offer only a sign-in the daemon starts.
import { expect, test } from "bun:test";
import {
  BUILTIN_STACK_IDS,
  STARTABLE_DEVICE_SIGN_INS,
  stackById,
  stackRouteForCatalogId,
} from "./components/modelStacks";
import { isDeviceSignIn, providerCatalog } from "./providerCatalog";

test("every device sign-in a provider stack offers is one the daemon starts", () => {
  expect(BUILTIN_STACK_IDS.length).toBeGreaterThan(5);
  const refused = BUILTIN_STACK_IDS.flatMap((id) =>
    stackById(id)!
      .methods.filter((method) => method.deviceProvider && !STARTABLE_DEVICE_SIGN_INS.includes(method.deviceProvider))
      .map((method) => `${id}: ${method.deviceProvider}`),
  );
  expect(refused).toEqual([]);
});

test("a stack with a device method names its provider, and every method id is offered once", () => {
  for (const id of BUILTIN_STACK_IDS) {
    const methods = stackById(id)!.methods;
    expect(new Set(methods.map((method) => method.id)).size).toBe(methods.length);
    for (const method of methods) if (method.id === "device") expect(method.deviceProvider).toBeTruthy();
  }
});

test("Connect opens a stack only on a way that stack offers", () => {
  const dangling = providerCatalog.flatMap((provider) => {
    const route = stackRouteForCatalogId(provider.id);
    const stack = route && stackById(route.stackId);
    if (!route || !stack) return [];
    return stack.methods.some((method) => method.id === route.methodId) ? [] : [`${provider.id}: ${route.methodId}`];
  });
  expect(dangling).toEqual([]);
});

test("a subscription whose device sign-in the daemon does not start is left out of Connect", () => {
  const offered = providerCatalog
    .filter(
      (provider) =>
        provider.kind === "subscription" &&
        isDeviceSignIn(provider.signIn) &&
        !STARTABLE_DEVICE_SIGN_INS.includes(provider.signIn) &&
        !provider.disabledReason,
    )
    .map(({ id }) => id);
  expect(offered).toEqual([]);
  // GitHub Copilot has no way to add one: no stack method, no Connect route.
  expect(stackById("copilot")?.methods).toEqual([]);
  expect(stackRouteForCatalogId("copilot")).toBeNull();
  // OpenRouter keeps its browser approval and its API key.
  expect(stackById("openrouter")?.methods.map((method) => method.id)).toEqual(["device", "key"]);
});
