// PostHog feature flag registry for the web app (project 244066).
//
// Every runtime flag the site evaluates is declared here, and
// scripts/lint-feature-flags.py (CI: workflow-guard-tests) enforces the
// rules from https://posthog.com/newsletter/feature-flag-mistakes:
//   - naming: kebab-case, positive phrasing, a type suffix
//     (-release | -experiment | -permission), no negations
//   - owner: a GitHub handle accountable for removing the flag
//   - reviewBy: a date; once past, CI warns, a change that edits that flag's
//     declaration fails until the flag is removed or the date is consciously
//     extended, and the daily review-drift issue pings the owner
//     (zombie-flag guard)
//   - defaultWhenUnavailable: the fallback when PostHog is unreachable or
//     slow — it must be the safe, always-working path
//   - single evaluation site: each key literal appears in exactly one
//     non-registry source file
// Retired keys are listed in scripts/retired-feature-flags.txt and must
// never be reused.

export type FeatureFlagDefinition = {
  readonly key: string;
  readonly owner: string;
  readonly description: string;
  readonly reviewBy: string;
  readonly defaultWhenUnavailable: boolean;
};

export const FEATURE_FLAGS = {
  iosComingSoon: {
    key: "ios-coming-soon-enabled-release",
    owner: "azooz2003-bit",
    description:
      "Shows Coming Soon instead of the cmux iPhone app (cmux-next-ios ComingSoonGate) until launch. The App Review demo account is exempt in the app.",
    reviewBy: "2027-03-01",
    defaultWhenUnavailable: false,
  },
  iosArtifactChip: {
    key: "ios-artifact-chip-enabled-release",
    owner: "lawrencecchen",
    description:
      "Shows the integrated Terminal Files chip and its count scan in the iOS terminal toolbar.",
    reviewBy: "2027-02-01",
    defaultWhenUnavailable: true,
  },
  goPlan: {
    key: "go-plan-enabled-release",
    owner: "lawrencecchen",
    description:
      "Enables Go purchases in the App Store. Web Plus is publicly available independently of this rollout.",
    reviewBy: "2026-12-01",
    defaultWhenUnavailable: false,
  },
} as const satisfies Record<string, FeatureFlagDefinition>;
