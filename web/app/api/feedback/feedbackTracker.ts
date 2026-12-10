// Forwards a `cmux feedback` CLI report to the feedback tracker with the
// server-side key (CMUX_FEEDBACK_TRACKER_*). The key never ships in the CLI,
// and nothing from the caller's request (IP, headers) goes upstream: only the
// validated fields.

import { z } from "zod";

// Best effort: a slow tracker must not hold the person's command.
const trackerTimeoutMs = 5_000;

export type FeedbackTracker = { url: string; apiKey: string; domain: string };

const metaString = z.string().trim().min(1).max(120);

export const cliFeedbackSchema = z.object({
  title: z.string().trim().min(8).max(200),
  body: z.string().max(20_000).optional().default(""),
  type: z.enum(["bug", "feature_request", "feedback"]).optional().default("feedback"),
  email: z.string().trim().email().max(320).optional(),
  meta: z.object({
    cliVersion: metaString,
    os: metaString,
    arch: metaString,
    agent: metaString.optional(),
  }),
});

export type CliFeedback = z.infer<typeof cliFeedbackSchema>;

/** What the upstream said, reduced to what the route answers. */
export type ForwardResult =
  | { kind: "sent"; id: string; similarCount: number }
  | { kind: "rejected"; error: "invalid_request" | "possible_secret"; message: string }
  | { kind: "rate_limited"; retryAfterSeconds?: number }
  | { kind: "unavailable" }
  | { kind: "not_configured" };

export async function forwardCliFeedback(
  report: CliFeedback,
  tracker: FeedbackTracker,
): Promise<ForwardResult> {
  const meta: Record<string, string> = {
    cliVersion: `cmux ${report.meta.cliVersion}`,
    os: `${report.meta.os} ${report.meta.arch}`,
  };
  if (report.meta.agent) meta.agent = report.meta.agent;

  let response: Response;
  try {
    response = await fetch(tracker.url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${tracker.apiKey}`,
      },
      body: JSON.stringify({
        domain: tracker.domain,
        title: report.title,
        // Never the reporter's email: it stays in cmux's own inbox.
        body: report.body.trim(),
        type: report.type,
        meta,
        maskSecrets: false,
      }),
      signal: AbortSignal.timeout(trackerTimeoutMs),
      cache: "no-store",
      // The request carries the server key: never follow it anywhere else.
      redirect: "error",
    });
  } catch {
    return { kind: "unavailable" };
  }

  let data: Record<string, unknown> = {};
  try {
    const parsed: unknown = await response.json();
    if (parsed && typeof parsed === "object") data = parsed as Record<string, unknown>;
  } catch {
    // A non-JSON answer is handled as an outage below.
  }

  if (response.status === 201 && typeof data.id === "string" && data.id) {
    const similar = typeof data.similarCount === "number" ? data.similarCount : 0;
    return { kind: "sent", id: data.id, similarCount: similar };
  }
  if (
    response.status === 400 &&
    (data.error === "invalid_request" || data.error === "possible_secret")
  ) {
    const message = typeof data.message === "string" ? data.message : "Invalid feedback";
    return { kind: "rejected", error: data.error, message };
  }
  if (response.status === 429) {
    const retry = data.retryAfterSeconds;
    return typeof retry === "number" && Number.isFinite(retry) && retry >= 0
      ? { kind: "rate_limited", retryAfterSeconds: retry }
      : { kind: "rate_limited" };
  }
  // Status only: a 401/403 here means a wrong or rotated key.
  console.error("feedback.route.tracker_failed", { status: response.status });
  return { kind: "unavailable" };
}
