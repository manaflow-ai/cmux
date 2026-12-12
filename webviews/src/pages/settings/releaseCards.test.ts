import { expect, test } from "bun:test";
import { releasedCard } from "./releaseCards";

test("Cloud's cards draw only with cmux Cloud released, Billing only with pricing", () => {
  const on = { cloudOn: true, pricingOn: true };
  expect(releasedCard("cloudEnvironments", on)).toBe(true);
  expect(releasedCard("billing", on)).toBe(true);
  expect(releasedCard("cloudEnvironments", { ...on, cloudOn: false })).toBe(false);
  expect(releasedCard("cloudCompute", { ...on, cloudOn: false })).toBe(false);
  expect(releasedCard("billing", { ...on, pricingOn: false })).toBe(false);
  expect(releasedCard("accounts", { cloudOn: false, pricingOn: false })).toBe(true);
});
