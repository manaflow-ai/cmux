import { checkRateLimit } from "@vercel/firewall";
import { NextResponse } from "next/server";
import { Resend } from "resend";
import { z } from "zod";

import { env } from "@/app/env";
import { reportMissingRateLimitRule } from "../../../services/rateLimitObservability";
import { recordSpanError, setSpanAttributes, withApiRouteSpan } from "../../../services/telemetry";


const feedbackRecipient = "feedback@manaflow.com";
const maxAttachmentCount = 10;
const maxAttachmentBytes = 4 * 1024 * 1024;
// Keep multipart requests below Vercel Functions' 4.5 MB request-body limit.
const maxTotalAttachmentBytes = 4 * 1024 * 1024;
const allowedImageTypes = new Set([
  "image/gif",
  "image/heic",
  "image/heif",
  "image/jpeg",
  "image/png",
  "image/tiff",
  "image/webp",
]);
const allowedVideoTypes = new Set([
  "video/mp4",
  "video/quicktime",
  "video/webm",
  "video/x-m4v",
]);
const allowedAttachmentTypes = new Set([
  ...allowedImageTypes,
  ...allowedVideoTypes,
]);

const feedbackSchema = z.object({
  email: z.string().trim().email().max(320),
  message: z.string().trim().min(1).max(4000),
  buildType: z.string().trim().max(20).optional().default(""),
  channel: z.string().trim().max(40).optional().default(""),
  appVersion: z.string().trim().max(120).optional().default(""),
  appBuild: z.string().trim().max(120).optional().default(""),
  appCommit: z.string().trim().max(120).optional().default(""),
  bundleIdentifier: z.string().trim().max(200).optional().default(""),
  osVersion: z.string().trim().max(200).optional().default(""),
  iosVersion: z.string().trim().max(200).optional().default(""),
  deviceModel: z.string().trim().max(200).optional().default(""),
  locale: z.string().trim().max(120).optional().default(""),
  pairedMacAppVersion: z.string().trim().max(200).optional().default(""),
  connectionState: z.string().trim().max(200).optional().default(""),
  recentErrorCodes: z.string().trim().max(1200).optional().default(""),
  hardwareModel: z.string().trim().max(120).optional().default(""),
  chip: z.string().trim().max(200).optional().default(""),
  memoryGB: z.string().trim().max(20).optional().default(""),
  architecture: z.string().trim().max(20).optional().default(""),
  displayInfo: z.string().trim().max(200).optional().default(""),
});

type PreparedAttachment = {
  content: Buffer;
  contentType: string;
  filename: string;
  size: number;
};

type PrepareAttachmentsResult =
  | { attachments: PreparedAttachment[] }
  | { errorResponse: Response };

export async function POST(request: Request) {
  return withApiRouteSpan(
    request,
    "/api/feedback",
    { "cmux.subsystem": "feedback", "cmux.feedback.operation": "send" },
    async (span): Promise<Response> => {
      const feedbackConfig = resolveFeedbackConfig();
      if (!feedbackConfig) {
        return jsonError("Feedback endpoint is not configured", 503);
      }

      if (process.env.VERCEL === "1") {
        if (!feedbackConfig.rateLimitId) {
          void reportMissingRateLimitRule({ route: "/api/feedback", reason: "unset" });
        }
      }
      if (process.env.VERCEL === "1" && feedbackConfig.rateLimitId) {
        let result: Awaited<ReturnType<typeof checkRateLimit>>;
        try {
          result = await checkRateLimit(feedbackConfig.rateLimitId, { request });
        } catch {
          console.error("feedback.route.rate_limit_error", {
            failure: "check_failed",
          });
          return jsonError("service_unavailable", 503);
        }
        const { error, rateLimited } = result;

        setSpanAttributes(span, { "cmux.rate_limited": rateLimited || error === "blocked" });
        if (rateLimited || error === "blocked") {
          return jsonError("Rate limit exceeded", 429);
        }

        if (error === "not-found") {
          // The rule was deleted; treat as "no limit" instead of taking the
          // endpoint down.
          void reportMissingRateLimitRule({ route: "/api/feedback", reason: "not-found" });
        } else if (error) {
          console.error("feedback.route.rate_limit_error", error);
          return jsonError("service_unavailable", 503);
        }
      }

      let formData: FormData;
      try {
        formData = await request.formData();
      } catch {
        return jsonError("Invalid multipart payload", 400);
      }

      const parsed = feedbackSchema.safeParse({
        email: getString(formData, "email"),
        message: getString(formData, "message"),
        buildType: getString(formData, "buildType"),
        channel: getString(formData, "channel"),
        appVersion: getString(formData, "appVersion"),
        appBuild: getString(formData, "appBuild"),
        appCommit: getString(formData, "appCommit"),
        bundleIdentifier: getString(formData, "bundleIdentifier"),
        osVersion: getString(formData, "osVersion"),
        iosVersion: getString(formData, "iosVersion"),
        deviceModel: getString(formData, "deviceModel"),
        locale: getString(formData, "locale"),
        pairedMacAppVersion: getString(formData, "pairedMacAppVersion"),
        connectionState: getString(formData, "connectionState"),
        recentErrorCodes: getString(formData, "recentErrorCodes"),
        hardwareModel: getString(formData, "hardwareModel"),
        chip: getString(formData, "chip"),
        memoryGB: getString(formData, "memoryGB"),
        architecture: getString(formData, "architecture"),
        displayInfo: getString(formData, "displayInfo"),
      });

      if (!parsed.success) {
        return jsonError("Invalid feedback payload", 400);
      }
      setSpanAttributes(span, {
        "cmux.feedback.message_length": parsed.data.message.length,
        "cmux.feedback.app_version_set": parsed.data.appVersion.length > 0,
      });

      const attachmentsResult = await prepareAttachments(
        formData.getAll("attachments"),
      );
      if ("errorResponse" in attachmentsResult) {
        return attachmentsResult.errorResponse;
      }

      const {
        appBuild, appCommit, appVersion, architecture, buildType, bundleIdentifier, channel,
        chip, connectionState, deviceModel, displayInfo, email, hardwareModel, iosVersion,
        locale, memoryGB, message, osVersion, pairedMacAppVersion, recentErrorCodes,
      } = parsed.data;
      const subject = buildSubject(email, message, appVersion, appBuild, buildType);
      const attachments = attachmentsResult.attachments;
      setSpanAttributes(span, {
        "cmux.feedback.attachment_count": attachments.length,
        "cmux.feedback.attachment_bytes": attachments.reduce((sum, attachment) => sum + attachment.size, 0),
      });
      const resend = new Resend(feedbackConfig.resendApiKey);

      const { error } = await resend.emails.send({
        from: `Manaflow <${feedbackConfig.fromEmail}>`,
        to: [feedbackRecipient],
        replyTo: email,
        subject,
        text: buildTextBody({
          email,
          message,
          buildType,
          channel,
          appVersion,
          appBuild,
          appCommit,
          bundleIdentifier,
          osVersion,
          iosVersion,
          deviceModel,
          locale,
          pairedMacAppVersion,
          connectionState,
          recentErrorCodes,
          hardwareModel,
          chip,
          memoryGB,
          architecture,
          displayInfo,
          attachments,
        }),
        html: buildHtmlBody({
          email,
          message,
          buildType,
          channel,
          appVersion,
          appBuild,
          appCommit,
          bundleIdentifier,
          osVersion,
          iosVersion,
          deviceModel,
          locale,
          pairedMacAppVersion,
          connectionState,
          recentErrorCodes,
          hardwareModel,
          chip,
          memoryGB,
          architecture,
          displayInfo,
          attachments,
        }),
        attachments: attachments.map((attachment) => ({
          content: attachment.content,
          contentType: attachment.contentType,
          filename: attachment.filename,
        })),
      });

      if (error) {
        recordSpanError(span, error);
        console.error("feedback.route.resend_failed", error);
        return jsonError("Failed to send feedback", 502);
      }

      return NextResponse.json(
        { ok: true },
        {
          headers: {
            "Cache-Control": "no-store",
          },
        },
      );
    },
  );
}

function resolveFeedbackConfig() {
  const resendApiKey = env.RESEND_API_KEY;
  const fromEmail = env.CMUX_FEEDBACK_FROM_EMAIL;
  // rateLimitId is optional: unset means the route runs without rate limiting.
  const rateLimitId = env.CMUX_FEEDBACK_RATE_LIMIT_ID;

  if (!resendApiKey || !fromEmail) {
    return null;
  }

  return {
    resendApiKey,
    fromEmail,
    rateLimitId,
  };
}

function getString(formData: FormData, key: string) {
  const value = formData.get(key);
  return typeof value === "string" ? value.trim() : "";
}

async function prepareAttachments(values: FormDataEntryValue[]): Promise<PrepareAttachmentsResult> {
  const files = values.filter(
    (value): value is File => value instanceof File && value.name.length > 0,
  );

  if (files.length > maxAttachmentCount) {
    return {
      errorResponse: jsonError("Too many files attached", 400),
    };
  }

  let totalSize = 0;
  const attachments: PreparedAttachment[] = [];

  for (const file of files) {
    const contentType = file.type.split(";")[0]?.trim().toLowerCase() ?? "";
    if (!allowedAttachmentTypes.has(contentType)) {
      return {
        errorResponse: jsonError("Unsupported attachment type", 415),
      };
    }

    if (file.size === 0) {
      return {
        errorResponse: jsonError("Attachment is empty", 400),
      };
    }

    if (file.size > maxAttachmentBytes) {
      return {
        errorResponse: jsonError("Attachment is too large", 413),
      };
    }

    totalSize += file.size;
    if (totalSize > maxTotalAttachmentBytes) {
      return {
        errorResponse: jsonError("Total attachment size is too large", 413),
      };
    }

    attachments.push({
      content: Buffer.from(await file.arrayBuffer()),
      contentType,
      filename: sanitizeFilename(file.name, contentType),
      size: file.size,
    });
  }

  return { attachments };
}

function buildSubject(
  email: string,
  message: string,
  appVersion: string,
  appBuild: string,
  buildType: string,
) {
  if (buildType.toLowerCase().includes("ios")) {
    return `cmux feedback [iOS ${appVersion || "unknown"} build ${appBuild || "unknown"}]`;
  }
  const firstNonEmptyLine =
    message
      .split(/\r?\n/)
      .map((line) => line.trim())
      .find(Boolean) ?? "Feedback";
  const summary =
    firstNonEmptyLine.length > 72
      ? `${firstNonEmptyLine.slice(0, 69)}...`
      : firstNonEmptyLine;
  // Stamp the build channel and version into the subject so every report is
  // self-identifying at a glance, e.g. "[beta v0.64.13]".
  const stampParts = [
    buildType ? buildType.toLowerCase() : "",
    appVersion ? `v${appVersion}` : "",
  ].filter(Boolean);
  const stamp = stampParts.length > 0 ? ` [${stampParts.join(" ")}]` : "";

  return `cmux feedback from ${email}${stamp}: ${summary}`;
}

function buildTextBody(input: {
  email: string;
  message: string;
  buildType: string;
  channel: string;
  appVersion: string;
  appBuild: string;
  appCommit: string;
  bundleIdentifier: string;
  osVersion: string;
  iosVersion: string;
  deviceModel: string;
  locale: string;
  pairedMacAppVersion: string;
  connectionState: string;
  recentErrorCodes: string;
  hardwareModel: string;
  chip: string;
  memoryGB: string;
  architecture: string;
  displayInfo: string;
  attachments: PreparedAttachment[];
}) {
  const attachmentLines =
    input.attachments.length === 0
      ? "Attachments: none"
      : [
          "Attachments:",
          ...input.attachments.map(
            (attachment, index) =>
              `- Attachment ${index + 1} (${attachment.contentType}, ${attachment.size} bytes)`,
          ),
        ].join("\n");

  return [
    `From: ${input.email}`,
    `Build type: ${input.buildType || "unknown"}`,
    `Channel: ${input.channel || input.buildType || "unknown"}`,
    `App version: ${input.appVersion || "unknown"}`,
    `App build: ${input.appBuild || "unknown"}`,
    `App commit: ${input.appCommit || "unknown"}`,
    `Bundle identifier: ${input.bundleIdentifier || "unknown"}`,
    `iOS version: ${input.iosVersion || input.osVersion || "unknown"}`,
    `Device model: ${input.deviceModel || input.hardwareModel || "unknown"}`,
    `Locale: ${input.locale || "unknown"}`,
    `Paired Mac app version: ${input.pairedMacAppVersion || "Unavailable"}`,
    `Connection state: ${input.connectionState || "Not connected"}`,
    `Recent non-content error codes: ${input.recentErrorCodes || "None observed"}`,
    `Hardware model: ${input.hardwareModel || "unknown"}`,
    `Chip: ${input.chip || "unknown"}`,
    `Memory: ${input.memoryGB || "unknown"}`,
    `Architecture: ${input.architecture || "unknown"}`,
    `Displays: ${input.displayInfo || "unknown"}`,
    attachmentLines,
    "",
    "Message:",
    input.message,
  ].join("\n");
}

function buildHtmlBody(input: {
  email: string;
  message: string;
  buildType: string;
  channel: string;
  appVersion: string;
  appBuild: string;
  appCommit: string;
  bundleIdentifier: string;
  osVersion: string;
  iosVersion: string;
  deviceModel: string;
  locale: string;
  pairedMacAppVersion: string;
  connectionState: string;
  recentErrorCodes: string;
  hardwareModel: string;
  chip: string;
  memoryGB: string;
  architecture: string;
  displayInfo: string;
  attachments: PreparedAttachment[];
}) {
  const attachmentMarkup =
    input.attachments.length === 0
      ? "<p><strong>Attachments:</strong> none</p>"
      : `<p><strong>Attachments:</strong></p><ul>${input.attachments
          .map(
            (attachment, index) =>
              `<li>Attachment ${index + 1} (${escapeHtml(
                attachment.contentType,
              )}, ${attachment.size} bytes)</li>`,
          )
          .join("")}</ul>`;

  return `
    <div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;color:#111827;line-height:1.5">
      <h1 style="font-size:18px;margin:0 0 16px">cmux feedback</h1>
      <p><strong>From:</strong> ${escapeHtml(input.email)}</p>
      <p><strong>Build type:</strong> ${escapeHtml(input.buildType || "unknown")}</p>
      <p><strong>Channel:</strong> ${escapeHtml(input.channel || input.buildType || "unknown")}</p>
      <p><strong>App version:</strong> ${escapeHtml(input.appVersion || "unknown")}</p>
      <p><strong>App build:</strong> ${escapeHtml(input.appBuild || "unknown")}</p>
      <p><strong>App commit:</strong> ${escapeHtml(input.appCommit || "unknown")}</p>
      <p><strong>Bundle identifier:</strong> ${escapeHtml(
        input.bundleIdentifier || "unknown",
      )}</p>
      <p><strong>iOS version:</strong> ${escapeHtml(input.iosVersion || input.osVersion || "unknown")}</p>
      <p><strong>Device model:</strong> ${escapeHtml(input.deviceModel || input.hardwareModel || "unknown")}</p>
      <p><strong>Locale:</strong> ${escapeHtml(input.locale || "unknown")}</p>
      <p><strong>Paired Mac app version:</strong> ${escapeHtml(input.pairedMacAppVersion || "Unavailable")}</p>
      <p><strong>Connection state:</strong> ${escapeHtml(input.connectionState || "Not connected")}</p>
      <p><strong>Recent non-content error codes:</strong> ${escapeHtml(input.recentErrorCodes || "None observed")}</p>
      <p><strong>Hardware model:</strong> ${escapeHtml(input.hardwareModel || "unknown")}</p>
      <p><strong>Chip:</strong> ${escapeHtml(input.chip || "unknown")}</p>
      <p><strong>Memory:</strong> ${escapeHtml(input.memoryGB || "unknown")}</p>
      <p><strong>Architecture:</strong> ${escapeHtml(input.architecture || "unknown")}</p>
      <p><strong>Displays:</strong> ${escapeHtml(input.displayInfo || "unknown")}</p>
      ${attachmentMarkup}
      <h2 style="font-size:15px;margin:24px 0 8px">Message</h2>
      <pre style="white-space:pre-wrap;font:13px/1.6 SFMono-Regular,Menlo,monospace;background:#f3f4f6;border-radius:10px;padding:12px">${escapeHtml(
        input.message,
      )}</pre>
    </div>
  `.trim();
}

const attachmentExtensionsByType: Record<string, readonly string[]> = {
  "image/gif": [".gif"],
  "image/heic": [".heic"],
  "image/heif": [".heif"],
  "image/jpeg": [".jpg", ".jpeg"],
  "image/png": [".png"],
  "image/tiff": [".tif", ".tiff"],
  "image/webp": [".webp"],
  "video/mp4": [".mp4"],
  "video/quicktime": [".mov"],
  "video/webm": [".webm"],
  "video/x-m4v": [".m4v"],
};

function sanitizeFilename(fileName: string, contentType: string) {
  const baseName = fileName.split(/[\\/]/).pop() ?? "";
  const cleaned = baseName
    .replace(/[\x00-\x1f\x7f"';\u202a-\u202e\u2066-\u2069]/g, "")
    .replace(/^\.+/, "")
    .trim();
  const allowedExts = attachmentExtensionsByType[contentType];
  const fallbackExt = allowedExts?.[0] ?? "";
  const rawName = cleaned.length > 0 ? cleaned : `attachment${fallbackExt}`;
  if (!allowedExts || allowedExts.length === 0) {
    return rawName.slice(0, 120);
  }
  const lower = rawName.toLowerCase();
  const matchedExt = allowedExts.find((ext) => lower.endsWith(ext));
  if (matchedExt) {
    const stem = rawName.slice(0, rawName.length - matchedExt.length) || "attachment";
    return `${stem.slice(0, 120 - matchedExt.length)}${matchedExt}`;
  }
  const dotIndex = rawName.lastIndexOf(".");
  const stem = (dotIndex > 0 ? rawName.slice(0, dotIndex) : rawName) || "attachment";
  return `${stem.slice(0, 120 - fallbackExt.length)}${fallbackExt}`;
}

function escapeHtml(value: string) {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function jsonError(message: string, status: number) {
  return NextResponse.json(
    { error: message },
    {
      status,
      headers: {
        "Cache-Control": "no-store",
      },
    },
  );
}
