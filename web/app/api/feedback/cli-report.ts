// The `cmux feedback` CLI path of /api/feedback: a JSON report the person
// confirmed in the CLI. It goes to the feedback tracker with the server's
// key; when the tracker is down or not configured, it goes to the feedback
// inbox by email instead. The reporter's email never goes to the tracker:
// when they gave one, the team inbox gets a copy with replyTo set and the
// tracker id. Title, body and email are never logged.

import { NextResponse } from "next/server";
import { Resend } from "resend";

import { setSpanAttributes } from "../../../services/telemetry";
import {
  type CliFeedback,
  cliFeedbackSchema,
  type FeedbackTracker,
  forwardCliFeedback,
} from "./feedbackTracker";

type Span = Parameters<typeof setSpanAttributes>[0];

export type CliFeedbackConfig = {
  tracker?: FeedbackTracker;
  email?: { resendApiKey: string; fromEmail: string; recipient: string };
};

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

  if (config.tracker) {
    const result = await forwardCliFeedback(report, config.tracker);
    setSpanAttributes(span, { "cmux.feedback.tracker_result": result.kind });
    switch (result.kind) {
      case "sent":
        if (report.email && config.email) {
          // The tracker has the report; a failed inbox copy only loses the reply address.
          const copied = await emailCliFeedback(report, config.email, result.id);
          setSpanAttributes(span, { "cmux.feedback.inbox_copy_sent": copied });
        }
        return cliJson({ ok: true, id: result.id, similarCount: result.similarCount }, 201);
      case "rejected":
        return cliError(result.error, result.message, 400);
      case "rate_limited":
        return cliJson(
          {
            error: "rate_limited",
            message: "Too many reports. Try again later.",
            ...(result.retryAfterSeconds === undefined
              ? {}
              : { retryAfterSeconds: result.retryAfterSeconds }),
          },
          429,
        );
      case "unavailable":
        break;
    }
  }

  if (!config.email) {
    return cliError("service_unavailable", "The feedback service is not available.", 503);
  }
  const sent = await emailCliFeedback(report, config.email);
  if (!sent) {
    return cliError("service_unavailable", "The feedback service is not available.", 502);
  }
  // The inbox has no report id, so the answer carries none.
  return cliJson({ ok: true, similarCount: 0 }, 201);
}

async function emailCliFeedback(
  report: CliFeedback,
  email: NonNullable<CliFeedbackConfig["email"]>,
  trackerId?: string,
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
      `Tracker id: ${trackerId ?? "none (the tracker did not take it)"}`,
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
