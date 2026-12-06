import type { ModelPoolAccountInput } from "./types";
import { readBoundedJsonRecord } from "./boundedJson";

const MAX_REQUEST_BYTES = 64 * 1024;
const MAX_LABEL_LENGTH = 120;

export async function readModelPoolAccountInput(
  request: Request,
): Promise<
  | { readonly ok: true; readonly value: ModelPoolAccountInput }
  | { readonly ok: false; readonly status: number }
> {
  const parsed = await readBoundedJsonRecord(request, MAX_REQUEST_BYTES);
  if (!parsed.ok) return parsed;
  const value = validateAccountInput(parsed.value);
  return value
    ? { ok: true, value }
    : { ok: false, status: 400 };
}

function validateAccountInput(
  body: Record<string, unknown>,
): ModelPoolAccountInput | null {
  const provider = body.provider;
  if (typeof provider !== "string") return null;
  const label = optionalLabel(body.label);
  if (label === false) return null;

  switch (provider) {
    case "claude":
      return claudeInput(body, label);
    case "anthropic-apikey":
      return apiKeyInput(body, "anthropic-apikey", "sk-ant-", label);
    case "codex":
      return codexInput(body, label);
    case "openai-apikey":
      return apiKeyInput(body, "openai-apikey", "sk-", label);
    default:
      return null;
  }
}

function claudeInput(
  body: Record<string, unknown>,
  label: string | undefined,
): ModelPoolAccountInput | null {
  const claudeAiOauth = body.claudeAiOauth;
  if (!isRecord(claudeAiOauth)) return null;
  if (
    !requiredString(claudeAiOauth.accessToken) ||
    !requiredString(claudeAiOauth.refreshToken)
  ) {
    return null;
  }
  const expiresAt = claudeAiOauth.expiresAt;
  if (
    typeof expiresAt !== "number" ||
    !Number.isFinite(expiresAt) ||
    expiresAt <= 0
  ) {
    return null;
  }
  return {
    provider: "claude",
    ...(label ? { label } : {}),
    claudeAiOauth: {
      accessToken: claudeAiOauth.accessToken.trim(),
      refreshToken: claudeAiOauth.refreshToken.trim(),
      expiresAt,
      ...optionalStringField(claudeAiOauth, "subscriptionType"),
      ...optionalStringField(claudeAiOauth, "rateLimitTier"),
    },
  };
}

function apiKeyInput(
  body: Record<string, unknown>,
  provider: "anthropic-apikey" | "openai-apikey",
  prefix: string,
  label: string | undefined,
): ModelPoolAccountInput | null {
  const apiKey = trimmedString(body.apiKey);
  return apiKey.startsWith(prefix)
    ? { provider, ...(label ? { label } : {}), apiKey }
    : null;
}

function codexInput(
  body: Record<string, unknown>,
  label: string | undefined,
): ModelPoolAccountInput | null {
  const tokens = body.tokens;
  if (!isRecord(tokens)) return null;
  if (
    !requiredString(tokens.accessToken) ||
    !requiredString(tokens.refreshToken) ||
    !requiredString(tokens.idToken) ||
    !requiredString(tokens.accountID)
  ) {
    return null;
  }
  return {
    provider: "codex",
    ...(label ? { label } : {}),
    tokens: {
      accessToken: tokens.accessToken.trim(),
      refreshToken: tokens.refreshToken.trim(),
      idToken: tokens.idToken.trim(),
      accountID: tokens.accountID.trim(),
    },
  };
}

function optionalLabel(value: unknown): string | false | undefined {
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "string") return false;
  const trimmed = value.trim();
  if (!trimmed) return undefined;
  return trimmed.length <= MAX_LABEL_LENGTH ? trimmed : false;
}

function requiredString(value: unknown): value is string {
  return typeof value === "string" && value.trim().length > 0;
}

function optionalStringField(
  record: Record<string, unknown>,
  key: string,
): Record<string, string> {
  const value = trimmedString(record[key]);
  return value ? { [key]: value } : {};
}

function trimmedString(value: unknown): string {
  return typeof value === "string" ? value.trim() : "";
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
