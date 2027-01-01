// The `cmux feedback` CLI path of /api/feedback: a JSON report the person
// confirmed in the CLI. It is kept in two places: cmux's own database
// (`cli_feedback_reports`) and the feedback tracker (server-side key). The
// tracker is best effort: its errors, refusals, rate limits and timeouts are
// recorded on the stored row and never fail the request. Only when neither
// place took the report does it go to the feedback inbox by email.
//
// A report that looks like it holds a secret is refused first, before it is
// stored or sent anywhere. The reporter's email never goes to the tracker:
// it is stored with the report, and the team inbox gets a copy with replyTo.
// Title, body and email are never logged.

import { NextResponse } from "next/server";
import { Resend } from "resend";

import { looksLikeSecret } from "../../../services/cliFeedback/secretCheck";
import { type CliFeedbackRow, storeCliFeedback } from "../../../services/cliFeedback/store";
import { setSpanAttributes } from "../../../services/telemetry";
import {
  type CliFeedback,
  cliFeedbackSchema,
  type FeedbackTracker,
  forwardCliFeedback,
  type ForwardResult,
} from "./feedbackTracker";

type Span = Parameters<typeof setSpanAttributes>[0];

export type CliFeedbackConfig = {
  tracker?: FeedbackTracker;
  email?: { resendApiKey: string; fromEmail: string; recipient: string };
};

const possibleSecretMessage =
  "The report looks like it contains a secret. Remove it and send again.";

export async function handleCliFeedback(
  request: Request,
  span: Span,
  config: CliFeedbackConfig,
): Promise<Response> {
  let raw: unknown;
  try {
    raw = await request.json();
  } catch {
    return cliError("invalid_request", "The report is not valid JSON.", 400);
  }
  const parsed = cliFeedbackSchema.safeParse(raw);
  if (!parsed.success) {
    const issue = parsed.error.issues[0];
    const field = issue?.path.join(".") || "report";
    return cliError("invalid_request", `${field}: ${issue?.message ?? "invalid"}`, 400);
  }
  const report = parsed.data;
  setSpanAttributes(span, {
    "cmux.feedback.source": "cli",
    "cmux.feedback.type": report.type,
    "cmux.feedback.message_length": report.body.length,
  });
  if (reportLooksSecret(report)) {
    setSpanAttributes(span, { "cmux.feedback.local_secret": true });
    return cliError("possible_secret", possibleSecretMessage, 400);
  }

  const tracked: ForwardResult = config.tracker
    ? await forwardCliFeedback(report, config.tracker)
    : { kind: "not_configured" };
  setSpanAttributes(span, { "cmux.feedback.tracker_result": tracked.kind });
  if (tracked.kind === "rejected" && tracked.error === "possible_secret") {
    // Stored nowhere: the person removes the secret and sends again.
    return cliError("possible_secret", tracked.message, 400);
  }

  const trackerId = tracked.kind === "sent" ? tracked.id : null;
  const similarCount = tracked.kind === "sent" ? tracked.similarCount : 0;
  const storedId = await storeCliFeedback(storedRow(report, tracked));
  setSpanAttributes(span, { "cmux.feedback.stored": storedId !== null });

  const id = storedId ?? trackerId;
  if (id) {
    // People see a report in the tracker; one the tracker did not take reaches them by the
    // inbox. A reply address also goes to the inbox. A failed copy never fails the report.
    if (config.email && wantsInboxCopy(report, trackerId)) {
      const copied = await emailCliFeedback(report, config.email, { storedId, trackerId });
      setSpanAttributes(span, { "cmux.feedback.inbox_copy_sent": copied });
    }
    return cliJson({ ok: true, id, similarCount }, 201);
  }

  // Neither the database nor the tracker took it: the inbox is the last place.
  if (!config.email) {
    return cliError("service_unavailable", "The feedback service is not available.", 503);
  }
  const sent = await emailCliFeedback(report, config.email, { storedId: null, trackerId: null });
  if (!sent) {
    return cliError("service_unavailable", "The feedback service is not available.", 503);
  }
  // The inbox has no report id, so the answer carries none.
  return cliJson({ ok: true, similarCount: 0 }, 201);
}

/** Every field the person or their CLI wrote, through the local secret check. */
function reportLooksSecret(report: CliFeedback): boolean {
  const { meta } = report;
  return looksLikeSecret(report.title, report.body, meta.cliVersion, meta.os, meta.arch, meta.agent ?? "");
}

/** A stored report goes to the inbox too when it has a reply address or the tracker missed it. */
function wantsInboxCopy(report: CliFeedback, trackerId: string | null): boolean {
  return Boolean(report.email) || trackerId === null;
}

/** The row kept in cmux's database: the report and the tracker's answer, no IP or headers. */
function storedRow(report: CliFeedback, tracked: ForwardResult): CliFeedbackRow {
  const sent = tracked.kind === "sent" ? tracked : undefined;
  return {
    type: report.type,
    title: report.title,
    body: report.body.trim(),
    email: report.email ?? null,
    cliVersion: report.meta.cliVersion,
    os: report.meta.os,
    arch: report.meta.arch,
    agent: report.meta.agent ?? null,
    trackerStatus: trackerStatus(tracked),
    trackerId: sent?.id ?? null,
    similarCount: sent?.similarCount ?? null,
  };
}

/** The stored tracker outcome: a closed set of words, never upstream text. */
function trackerStatus(result: ForwardResult): string {
  switch (result.kind) {
    case "sent":
    case "rate_limited":
    case "unavailable":
    case "not_configured":
      return result.kind;
    case "rejected":
      return result.error;
  }
}

async function emailCliFeedback(
  report: CliFeedback,
  email: NonNullable<CliFeedbackConfig["email"]>,
  ids: { storedId: string | null; trackerId: string | null },
): Promise<boolean> {
  const message = {
    from: `Manaflow <${email.fromEmail}>`,
    to: [email.recipient],
    ...(report.email ? { replyTo: report.email } : {}),
    subject: `cmux CLI feedback [${report.type}] ${report.title.replace(/[\r\n]+/g, " ")}`,
    text: [
      `Type: ${report.type}`,
      `CLI version: ${report.meta.cliVersion}`,
      `OS: ${report.meta.os} ${report.meta.arch}`,
      `Agent: ${report.meta.agent ?? "none"}`,
      `Reply to: ${report.email ?? "not given"}`,
      `Report id: ${ids.storedId ?? "none (the database did not take it)"}`,
      `Tracker id: ${ids.trackerId ?? "none (the tracker did not take it)"}`,
      "",
      report.title,
      "",
      report.body.trim(),
    ].join("\n"),
  };
  let failure: string | undefined;
  try {
    const { error } = await new Resend(email.resendApiKey).emails.send(message);
    failure = error ? error.name : undefined;
  } catch {
    failure = "send_threw";
  }
  if (failure) {
    // The provider error name carries no report content.
    console.error("feedback.route.cli_email_failed", { name: failure });
    return false;
  }
  return true;
}

export function cliError(error: string, message: string, status: number): Response {
  return cliJson({ error, message }, status);
}

function cliJson(body: Record<string, unknown>, status: number): Response {
  return NextResponse.json(body, { status, headers: { "Cache-Control": "no-store" } });
}
