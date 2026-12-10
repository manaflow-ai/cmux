// Stores each `cmux feedback` report in cmux's own database
// (`cli_feedback_reports`), whatever the feedback tracker answered. A storage
// failure never throws: the route then relies on the tracker or the inbox.
// Errors are logged by name and SQLSTATE only, never with report content.

import { cloudDb } from "../../db/client";
import { cliFeedbackReports } from "../../db/schema";

const storeTimeoutMs = 5_000;

export type CliFeedbackRow = {
  type: string;
  title: string;
  body: string;
  email: string | null;
  cliVersion: string;
  os: string;
  arch: string;
  agent: string | null;
  trackerStatus: string;
  trackerId: string | null;
  similarCount: number | null;
};

/** The stored row's id, or null when it could not be stored in time. */
export async function storeCliFeedback(row: CliFeedbackRow): Promise<string | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<null>((resolve) => {
    timer = setTimeout(() => {
      console.error("feedback.store.timeout");
      resolve(null);
    }, storeTimeoutMs);
  });
  const insert = (async () => {
    try {
      const [stored] = await cloudDb()
        .insert(cliFeedbackReports)
        .values(row)
        .returning({ id: cliFeedbackReports.id });
      return stored?.id ?? null;
    } catch (error) {
      const code = (error as { code?: unknown } | null)?.code;
      console.error("feedback.store.failed", {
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
