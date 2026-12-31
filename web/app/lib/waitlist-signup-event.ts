import type { WaitlistPlatform } from "./download";

/**
 * The PostHog event for a waitlist signup: which platforms and where on the
 * page, under a fresh id with no person profile. The email address is not in
 * it; /api/waitlist keeps the signup in our own database.
 */
export function waitlistSignupEvent(
  platforms: readonly WaitlistPlatform[],
  location: string,
  apiKey: string,
) {
  return {
    api_key: apiKey,
    event: "cmuxterm_waitlist_signup",
    properties: {
      distinct_id: crypto.randomUUID(),
      platforms: [...platforms],
      location,
      $process_person_profile: false,
    },
    timestamp: new Date().toISOString(),
  };
}
