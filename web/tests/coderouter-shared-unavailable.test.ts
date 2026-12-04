import { describe, expect, test } from "bun:test";
import { sharedAccountsFailureState } from "../services/coderouter/dashboardOverview";
import { createHostedModelPoolClient, HostedModelPoolError, HostedModelPoolUnreachableError } from "../services/modelPool/hostedClient";

// Regression: with sr.cmux.com gone from DNS, the dashboard said "Some
// accounts could not load ... Try again shortly" forever and logged nothing.
describe("shared accounts when the hosted service cannot be reached", () => {
  test("a network failure is an unreachable error, distinct from an HTTP refusal", async () => {
    const client = createHostedModelPoolClient({
      baseUrl: "https://sr.example.test",
      fetch: (async () => { throw new TypeError("fetch failed: getaddrinfo ENOTFOUND sr.example.test"); }) as unknown as typeof fetch,
    });
    const error = await client.listAccounts("tenant").catch((caught: unknown) => caught);
    expect(error).toBeInstanceOf(HostedModelPoolUnreachableError);
    expect(error).toBeInstanceOf(HostedModelPoolError);
  });

  test("unreachable maps to its own state; anything else stays a load error", () => {
    expect(sharedAccountsFailureState(new HostedModelPoolUnreachableError())).toEqual({ kind: "unavailable" });
    expect(sharedAccountsFailureState(new HostedModelPoolError("hosted model pool gateway request failed", 500))).toEqual({ kind: "error" });
    expect(sharedAccountsFailureState(new Error("boom"))).toEqual({ kind: "error" });
  });
});
