import { z } from "zod";
import type {
  DashboardBillingResponse,
  NextCloudBillingJson,
  PersonalBillingJson,
  TeamBillingViewJson,
} from "@/services/billing/dashboardBilling";
import type { BillingTeamSummary } from "@/services/billing/teamBillingView";

const priceSchema = z.object({
  amountUsd: z.number(),
  interval: z.enum(["month", "year"]),
});

const billingManagementSchema = z.enum(["stripe", "external", "none"]);

export const teamBillingViewSchema = z.discriminatedUnion("status", [
  z.object({
    status: z.literal("ready"),
    team: z.object({ id: z.string(), displayName: z.string().nullable() }),
    role: z.enum(["admin", "member"]),
    canManageBilling: z.boolean(),
    planId: z.string(),
    billingManagement: billingManagementSchema,
    granted: z.boolean(),
    subscription: z.object({
      status: z.string(),
      seats: z.number().nullable(),
      currentPeriodEnd: z.string().nullable(),
      cancelAtPeriodEnd: z.boolean(),
      price: priceSchema.nullable(),
    }).nullable(),
    seats: z.number().nullable(),
    memberCount: z.number().nullable(),
    overSeat: z.boolean(),
    paymentPastDue: z.boolean(),
    enterprise: z.object({
      label: z.string(),
      monthlyPriceUsd: z.number().nullable(),
      maxActiveVms: z.number().nullable(),
      poolVcpus: z.number().nullable(),
      poolMemoryMb: z.number().nullable(),
      maxMemoryMb: z.number(),
      maxVcpus: z.number(),
    }).nullable(),
  }),
  z.object({ status: z.literal("personal") }),
  z.object({ status: z.literal("not_found"), teamId: z.string() }),
  z.object({ status: z.literal("unavailable"), teamId: z.string() }),
]) satisfies z.ZodType<TeamBillingViewJson>;

const personalBillingSchema = z.object({
  planStatus: z.object({
    isPro: z.boolean(),
    planId: z.string(),
    billingManagement: billingManagementSchema,
    billingSource: z.enum(["stripe", "apple", "none"]),
    manageUrl: z.string().nullable(),
    appStoreSubscription: z.boolean(),
    foundersEdition: z.boolean(),
  }),
  subscription: z.object({
    plan: z.string().nullable(),
    status: z.string(),
    currentPeriodEnd: z.string().nullable(),
    cancelAtPeriodEnd: z.boolean(),
    price: priceSchema.nullable(),
  }).nullable(),
  goPlanEnabled: z.boolean(),
  hasPaidManualGrant: z.boolean(),
  vaultEnabled: z.boolean(),
}) satisfies z.ZodType<PersonalBillingJson>;

const billingTeamSummarySchema = z.object({
  id: z.string(),
  displayName: z.string().nullable(),
  personal: z.boolean(),
  planId: z.string().nullable(),
}) satisfies z.ZodType<BillingTeamSummary>;

const nextPlanIdSchema = z.enum(["next_plus", "next_pro", "next_max"]);

const nextCloudBillingSchema = z.object({
  planId: nextPlanIdSchema.nullable(),
  source: z.enum(["subscription", "grant"]).nullable(),
  checkoutAvailable: z.object({ next_plus: z.boolean(), next_pro: z.boolean(), next_max: z.boolean() }),
  subscriptionPrice: priceSchema.nullable().optional(),
}) satisfies z.ZodType<NextCloudBillingJson>;

export const dashboardBillingSchema = z.object({
  selectedTeamId: z.string(),
  personal: personalBillingSchema.nullable(),
  team: teamBillingViewSchema.nullable(),
  teams: z.array(billingTeamSummarySchema).readonly(),
  next: nextCloudBillingSchema.optional(),
}) satisfies z.ZodType<DashboardBillingResponse>;
