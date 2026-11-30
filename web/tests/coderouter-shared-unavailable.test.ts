import { describe, expect, test } from "bun:test";
import { sharedAccountsFailureState } from "../services/coderouter/dashboardOverview";
import { createHostedGatewayClient, HostedGatewayError, HostedGatewayUnreachableError } from "../services/gateway/hostedClient";

// Regression: with sr.cmux.com gone from DNS, the dashboard said "Some
// accounts could not load ... Try again shortly" forever and logged nothing.
describe("shared accounts when the hosted service cannot be reached", () => {
  test("a network failure is an unreachable error, distinct from an HTTP refusal", async () => {
    const client = createHostedGatewayClient({
      baseUrl: "https://sr.example.test",
      fetch: (async () => { throw new TypeError("fetch failed: getaddrinfo ENOTFOUND sr.example.test"); }) as unknown as typeof fetch,
    });
    const error = await client.listAccounts("tenant").catch((caught: unknown) => caught);
    expect(error).toBeInstanceOf(HostedGatewayUnreachableError);
    expect(error).toBeInstanceOf(HostedGatewayError);
  });

  test("unreachable maps to its own state; anything else stays a load error", () => {
    expect(sharedAccountsFailureState(new HostedGatewayUnreachableError())).toEqual({ kind: "unavailable" });
    expect(sharedAccountsFailureState(new HostedGatewayError("hosted Account gateway request failed", 500))).toEqual({ kind: "error" });
    expect(sharedAccountsFailureState(new Error("boom"))).toEqual({ kind: "error" });
  });
});
