import { checkRateLimit } from "@vercel/firewall";
import { NextResponse } from "next/server";
import { z } from "zod";

import { env } from "@/app/env";
import { reportMissingRateLimitRule } from "../../../services/rateLimitObservability";
import { storeWaitlistSignup } from "../../../services/waitlist/store";
import {
  recordSpanError,
  setSpanAttributes,
  withApiRouteSpan,
} from "../../../services/telemetry";
import { checkEmailDeliverable } from "./email-check";


const WAITLIST_PLATFORMS = ["linux", "android", "windows"] as const;

const PLATFORM_LABELS: Record<(typeof WAITLIST_PLATFORMS)[number], string> = {
  linux: "Linux",
  android: "Android",
  windows: "Windows",
};

const waitlistSchema = z.object({
  email: z.string().trim().email().max(320),
  platforms: z
    .array(z.enum(WAITLIST_PLATFORMS))
    .min(1)
    .max(WAITLIST_PLATFORMS.length),
  location: z.string().trim().max(64).optional().default(""),
  // The client calls this route twice: first to validate the email
  // (`notify: false`), then to keep the signup and ping Slack (`notify: true`). Defaults to
  // `true` so a caller that omits the flag (e.g. a stale page bundle loaded
  // before this change) keeps the original notify-on-valid behavior.
  notify: z.boolean().optional().default(true),
});

/**
 * Gates and announces waitlist signups. It (1) checks that the email's domain
 * can plausibly receive mail (MX/disposable check) so bogus addresses never get
 * recorded, and (2) when `notify` is set, keeps the signup in our database
 * (`waitlist_signups`) and pings Slack. PostHog gets only an anonymous count
 * from the client. An undeliverable email is rejected before anything is kept.
 */
export async function POST(request: Request) {
  return withApiRouteSpan(
    request,
    "/api/waitlist",
    { "cmux.subsystem": "waitlist", "cmux.waitlist.operation": "notify" },
    async (span): Promise<Response> => {
      // Rate-limit the whole public endpoint up front, before the DNS lookups
      // below. The validate phase resolves a user-supplied domain (MX + A/AAAA),
      // and unique domains miss the cache, so an unthrottled path would let a
      // public POST flood the resolver as well as Slack. Reuses the feedback
      // rule. Only active on Vercel.
      if (process.env.VERCEL === "1" && !env.CMUX_FEEDBACK_RATE_LIMIT_ID) {
        void reportMissingRateLimitRule({ route: "/api/waitlist", reason: "unset" });
      }
      if (process.env.VERCEL === "1" && env.CMUX_FEEDBACK_RATE_LIMIT_ID) {
        let result: Awaited<ReturnType<typeof checkRateLimit>>;
        try {
          result = await checkRateLimit(env.CMUX_FEEDBACK_RATE_LIMIT_ID, {
            request,
          });
        } catch {
          console.error("waitlist.route.rate_limit_error", {
            failure: "check_failed",
          });
          return jsonError("service_unavailable", 503);
        }
        const { error, rateLimited } = result;
        setSpanAttributes(span, {
          "cmux.rate_limited": rateLimited || error === "blocked",
        });
        if (rateLimited || error === "blocked") {
          return jsonError("Rate limit exceeded", 429);
        }
        if (error === "not-found") {
          // The rule was deleted; treat as "no limit" instead of taking the
          // endpoint down.
          void reportMissingRateLimitRule({ route: "/api/waitlist", reason: "not-found" });
        } else if (error) {
          console.error("waitlist.route.rate_limit_error", error);
          return jsonError("service_unavailable", 503);
        }
      }

      let payload: unknown;
      try {
        payload = await request.json();
      } catch {
        return jsonError("Invalid JSON payload", 400);
      }

      const parsed = waitlistSchema.safeParse(payload);
      if (!parsed.success) {
        return jsonError("Invalid waitlist payload", 400);
      }
      const { email, platforms, location, notify } = parsed.data;
      setSpanAttributes(span, {
        "cmux.waitlist.platform_count": platforms.length,
        "cmux.waitlist.location": location,
      });

      // Reject addresses whose domain can't receive mail (typos, fake domains,
      // disposable inboxes) before the client records the signup. Transient DNS
      // failures resolve to "unknown" and fail open so a resolver hiccup never
      // blocks a real signup.
      const deliverable = await checkEmailDeliverable(email);
      setSpanAttributes(span, { "cmux.waitlist.email_check": deliverable });
      if (deliverable === "invalid") {
        return ok({ valid: false });
      }

      // Email looks deliverable. The validate-only first phase stops here; the
      // `notify` call keeps the signup in our database and fans out to Slack.
      if (!notify) {
        return ok({ valid: true, slack: "skipped" });
      }

      const stored = (await storeWaitlistSignup({ email, platforms, location })) !== null;
      setSpanAttributes(span, { "cmux.waitlist.stored": stored });

      const webhookUrl = env.SLACK_WAITLIST_WEBHOOK_URL;
      if (!webhookUrl) {
        return ok({ valid: true, stored, slack: "skipped" });
      }

      try {
        // Platform labels come from a fixed enum; email + location are
        // user-controlled, so escape Slack mrkdwn metacharacters (`&`, `<`, `>`)
        // to keep `<!channel>`, `<@USER>`, and link syntax from rendering or
        // notifying the channel.
        const platformList = platforms
          .map((p) => PLATFORM_LABELS[p])
          .join(", ");
        const fromSuffix = location
          ? ` (from ${escapeSlack(location)})`
          : "";
        const res = await fetch(webhookUrl, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            text: `:tada: New waitlist signup: *${escapeSlack(email)}* for *${platformList}*${fromSuffix}`,
          }),
        });
        if (!res.ok) {
          // The signup is kept; a Slack failure must not ask the visitor to retry.
          recordSpanError(span, new Error(`slack webhook ${res.status}`));
          return ok({ valid: true, stored, slack: "failed" });
        }
      } catch (error) {
        recordSpanError(span, error);
        return ok({ valid: true, stored, slack: "failed" });
      }

      return ok({ valid: true, stored, slack: "sent" });
    },
  );
}

// Escape the characters Slack treats specially in mrkdwn so user-controlled
// text can't inject links, mentions, or channel broadcasts.
function escapeSlack(value: string): string {
  return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

function ok(extra: Record<string, unknown>) {
  return NextResponse.json(
    { ok: true, ...extra },
    { headers: { "Cache-Control": "no-store" } },
  );
}

function jsonError(message: string, status: number) {
  return NextResponse.json(
    { error: message },
    { status, headers: { "Cache-Control": "no-store" } },
  );
}
