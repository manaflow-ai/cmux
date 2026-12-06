import { expect, test } from "bun:test";
import { waitlistSignupEvent } from "../app/lib/waitlist-signup-event";

// The waitlist form tells PostHog only that someone signed up and for which
// platforms. The email address goes to our own database (/api/waitlist).
test("the waitlist signup event carries no email and makes no person", () => {
  const event = waitlistSignupEvent(["linux", "windows"], "hero", "phc_key");

  expect(event).toMatchObject({
    api_key: "phc_key",
    event: "cmuxterm_waitlist_signup",
    properties: {
      platforms: ["linux", "windows"],
      location: "hero",
      $process_person_profile: false,
    },
  });
  expect(JSON.stringify(event)).not.toContain("@");
  expect(event.properties).not.toHaveProperty("$set");
  expect(event.properties).not.toHaveProperty("$set_once");
  expect(event.properties).not.toHaveProperty("email");
});
