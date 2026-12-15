export type LegacyModelPoolRuntimeEnv = Record<string, string | undefined>;

export type LegacyModelPoolRetirementConfig = {
  readonly baseUrl: string;
  readonly adminToken: string;
};

export type LegacyModelPoolMigrationInput = {
  readonly destinationUrl: string;
  readonly tenantKey: string;
  readonly finalizeSource: boolean;
};

export type LegacyModelPoolRetirementClient = {
  readonly revokeTenant: (
    tenantId: string,
    options?: { readonly signal?: AbortSignal },
  ) => Promise<{ readonly revoked: boolean }>;
  readonly migrateTenant: (
    tenantId: string,
    input: LegacyModelPoolMigrationInput,
  ) => Promise<{
    readonly migrated: number;
    readonly sourceFinalized: boolean;
  }>;
};

export class LegacyModelPoolRetirementError extends Error {
  constructor(
    readonly operation: "revoke" | "migrate",
    readonly status: number | null,
  ) {
    super(`legacy model pool gateway ${operation} failed`);
    this.name = "LegacyModelPoolRetirementError";
  }
}

export function legacyModelPoolRetirementConfig(
  runtimeEnv: LegacyModelPoolRuntimeEnv = process.env,
): LegacyModelPoolRetirementConfig {
  const adminToken = runtimeEnv.SUBROUTER_ADMIN_TOKEN?.trim();
  if (!adminToken) {
    throw new Error("legacy model pool gateway retirement is not configured");
  }
  // The staging legacy service (model-pool-staging.cmux.dev) is retired, so only
  // production has a default source; other environments must name one.
  const configured = runtimeEnv.SUBROUTER_BASE_URL?.trim() ||
    (runtimeEnv.VERCEL_ENV === "production" ? "https://subrouter.cmux.dev" : "");
  if (!configured) {
    throw new Error("legacy model pool gateway retirement is not configured");
  }
  const baseUrl = configured.replace(/\/+$/, "");
  assertSafeBaseUrl(baseUrl);
  return { baseUrl, adminToken };
}

export function createLegacyModelPoolRetirementClient(
  options: LegacyModelPoolRetirementConfig & {
    readonly fetch?: typeof fetch;
  },
): LegacyModelPoolRetirementClient {
  const baseUrl = options.baseUrl.replace(/\/+$/, "");
  assertSafeBaseUrl(baseUrl);
  const adminToken = options.adminToken.trim();
  if (!adminToken) {
    throw new Error("legacy model pool gateway retirement is not configured");
  }
  const fetchImpl = options.fetch ?? fetch;

  const request = async (
    tenantId: string,
    action: "revoke" | "migrate",
    init: RequestInit,
  ): Promise<Response> => {
    let response: Response;
    try {
      response = await fetchImpl(
        `${baseUrl}/admin/tenants/${encodeURIComponent(tenantId)}/${
          action === "revoke" ? "revoke" : "migrate-hosted"
        }`,
        {
          ...init,
          headers: {
            authorization: `Bearer ${adminToken}`,
            "content-type": "application/json",
            ...init.headers,
          },
          signal: init.signal ?? AbortSignal.timeout(30_000),
        },
      );
    } catch {
      throw new LegacyModelPoolRetirementError(action, null);
    }
    return response;
  };

  return {
    revokeTenant: async (tenantId, options) => {
      const response = await request(tenantId, "revoke", {
        method: "POST",
        signal: options?.signal,
      });
      if (response.status === 404) return { revoked: false };
      if (!response.ok) {
        throw new LegacyModelPoolRetirementError("revoke", response.status);
      }
      return { revoked: true };
    },
    migrateTenant: async (tenantId, input) => {
      const response = await request(tenantId, "migrate", {
        method: "POST",
        body: JSON.stringify(input),
      });
      if (!response.ok) {
        throw new LegacyModelPoolRetirementError("migrate", response.status);
      }
      const body = await safeJson(response, "migrate");
      if (
        !isRecord(body) ||
        body.ok !== true ||
        !Number.isSafeInteger(body.migrated) ||
        (body.migrated as number) < 0 ||
        body.sourceFinalized !== input.finalizeSource
      ) {
        throw new LegacyModelPoolRetirementError("migrate", response.status);
      }
      return {
        migrated: body.migrated as number,
        sourceFinalized: body.sourceFinalized as boolean,
      };
    },
  };
}

async function safeJson(
  response: Response,
  operation: "revoke" | "migrate",
): Promise<unknown> {
  try {
    return await response.json();
  } catch {
    throw new LegacyModelPoolRetirementError(operation, response.status);
  }
}

function assertSafeBaseUrl(raw: string): void {
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    throw new Error("legacy model pool gateway retirement URL is invalid");
  }
  const loopback = parsed.hostname === "localhost" ||
    parsed.hostname === "127.0.0.1" || parsed.hostname === "[::1]";
  if (
    parsed.username ||
    parsed.password ||
    parsed.search ||
    parsed.hash ||
    (parsed.protocol !== "https:" && !(parsed.protocol === "http:" && loopback))
  ) {
    throw new Error("legacy model pool gateway retirement URL is invalid");
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
