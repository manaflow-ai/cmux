// Stores each waitlist signup in cmux's own database (`waitlist_signups`), so
// the list of people to tell does not live in the analytics tool. A storage
// failure never throws: the route still notifies Slack, which names the email.
// Errors are logged by name and SQLSTATE only, never with the email.

import { cloudDb } from "../../db/client";
import { waitlistSignups } from "../../db/schema";

const storeTimeoutMs = 5_000;

export type WaitlistSignupRow = {
  email: string;
  platforms: string[];
  location: string;
};

/** The stored row's id, or null when it could not be stored in time. */
export async function storeWaitlistSignup(row: WaitlistSignupRow): Promise<string | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<null>((resolve) => {
    timer = setTimeout(() => {
      console.error("waitlist.store.timeout");
      resolve(null);
    }, storeTimeoutMs);
  });
  const insert = (async () => {
    try {
      const [stored] = await cloudDb()
        .insert(waitlistSignups)
        .values(row)
        .returning({ id: waitlistSignups.id });
      return stored?.id ?? null;
    } catch (error) {
      const code = (error as { code?: unknown } | null)?.code;
      console.error("waitlist.store.failed", {
        name: error instanceof Error ? error.name : "unknown",
        ...(typeof code === "string" ? { code } : {}),
      });
      return null;
    }
  })();
  try {
    return await Promise.race([insert, timeout]);
  } finally {
    clearTimeout(timer);
  }
}
