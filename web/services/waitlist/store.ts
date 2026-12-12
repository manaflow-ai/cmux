// Stores each waitlist signup in cmux's own database (`waitlist_signups`), so
// the list of people to tell does not live in the analytics tool. A storage
// failure never throws. One row per email (lowercased): signing up again adds
// the new platforms, so a retry after a slow write never makes a second row.
// Errors are logged by name and SQLSTATE only, never with the email.

import { sql } from "drizzle-orm";

import { cloudDb } from "../../db/client";
import { runWithCloudDbQuerySignal } from "../../db/queryScope";
import { waitlistSignups } from "../../db/schema";

const storeTimeoutMs = 5_000;

export type WaitlistSignupRow = {
  email: string;
  platforms: string[];
  location: string;
};

/** The stored row's id, or null when it could not be stored in time. */
export async function storeWaitlistSignup(row: WaitlistSignupRow): Promise<string | null> {
  const controller = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<null>((resolve) => {
    timer = setTimeout(() => {
      controller.abort();
      console.error("waitlist.store.timeout");
      resolve(null);
    }, storeTimeoutMs);
  });
  const insert = runWithCloudDbQuerySignal(controller.signal, async () => {
    try {
      const [stored] = await cloudDb()
        .insert(waitlistSignups)
        .values({ ...row, email: row.email.trim().toLowerCase() })
        .onConflictDoUpdate({
          target: waitlistSignups.email,
          set: {
            platforms: sql`array(select distinct unnest(${waitlistSignups.platforms} || excluded.platforms) order by 1)`,
          },
        })
        .returning({ id: waitlistSignups.id });
      return stored?.id ?? null;
    } catch (error) {
      if (controller.signal.aborted) return null;
      const code = (error as { code?: unknown } | null)?.code;
      console.error("waitlist.store.failed", {
        name: error instanceof Error ? error.name : "unknown",
        ...(typeof code === "string" ? { code } : {}),
      });
      return null;
    }
  });
  try {
    return await Promise.race([insert, timeout]);
  } finally {
    clearTimeout(timer);
  }
}
