// The NEXT web checkout offers, shared by onboarding and the Cloud upgrade sheet. Existing account
// balances and quotas come from the server. Classic plans have separate prices and limits.
export const NEXT_PLAN_OFFERS = {
  // l10n-allow: product names.
  next_plus: { name: "cmux NEXT Plus", shortName: "Plus", price: "$20", cpu: 4, memory: 16, disk: 64, maxActive: 8 },
  // l10n-allow: product names.
  next_pro: { name: "cmux NEXT Pro", shortName: "Pro", price: "$50", cpu: 8, memory: 32, disk: 128, maxActive: 32 },
  // l10n-allow: product names.
  next_max: { name: "cmux NEXT Max", shortName: "Max", price: "$200", cpu: 32, memory: 64, disk: 256, maxActive: 64 },
} as const;
