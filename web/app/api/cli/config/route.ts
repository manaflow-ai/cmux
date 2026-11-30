import {
  hostedGatewayBaseURL,
} from "@/services/gateway/constants";
import { GATEWAY_API_PREFIX, GATEWAY_CODE, GATEWAY_ENV } from "@/services/gateway/wireNames";


const DEFAULT_STACK_API_URL = "https://api.stack-auth.com/api/v1";
const PRODUCTION_CODEROUTER_HOSTS = new Set([
  "coderouter.dev",
  "www.coderouter.dev",
]);

// This metadata is informational for now. Keep the legacy `version` field
// below for clients that already consume the config response, and do not gate
// the response on a client version until the released clients have had time
// to learn this contract.
const CLIENT_CONTRACT = {
  protocolVersion: 4,
  minCliVersion: "0.2.3",
  requiredFeatures: ["coderouter", "organizations"],
} as const;

export function GET(request: Request): Response {
  const projectId = process.env.NEXT_PUBLIC_STACK_PROJECT_ID?.trim();
  const publishableClientKey =
    process.env.NEXT_PUBLIC_STACK_PUBLISHABLE_CLIENT_KEY?.trim();
  if (!projectId) {
    return unavailableResponse();
  }
  const configuredHostedURL = process.env[GATEWAY_ENV.hostedUrl]?.trim();
  let hostedGateway:
    | { readonly url: string; readonly exchangeUrl: string }
    | undefined;
  if (configuredHostedURL) {
    let gatewayUrl: string;
    try {
      gatewayUrl = hostedGatewayBaseURL(configuredHostedURL);
    } catch {
      return unavailableResponse();
    }
    hostedGateway = {
      url: gatewayUrl,
      exchangeUrl: new URL(
        `${GATEWAY_API_PREFIX}/tenant-exchange`,
        request.url,
      ).toString(),
    };
  }

  return Response.json(
    {
      version: 4,
      clientContract: CLIENT_CONTRACT,
      auth: {
        apiUrl:
          process.env.NEXT_PUBLIC_STACK_API_URL?.trim() ||
          DEFAULT_STACK_API_URL,
        projectId,
        // Omitted when the project does not require one; clients then send no
        // key, which Stack accepts, instead of a key that can be revoked.
        ...(publishableClientKey ? { publishableClientKey } : {}),
        // Start and complete the CLI login against the same deployment so the
        // confirmation page uses the Stack project that issued the login code.
        confirmUrl: cliAuthConfirmationURL(request),
      },
      coderouter: {
        sessionUrl: new URL("/api/coderouter/session", request.url).toString(),
        accountsUrl: new URL("/api/coderouter/accounts", request.url).toString(),
        organizationsUrl: new URL(
          "/api/coderouter/organizations",
          request.url,
        ).toString(),
        apiKeysSelfUrl: new URL(
          "/api/coderouter/api-keys/self",
          request.url,
        ).toString(),
        openaiBaseUrl: new URL("/v1", request.url).toString(),
      },
      // Hosted account gateway is opt-in. Do not advertise the retired default
      // origin to released sr clients when the deployment has no hosted URL.
      // fleet-only-ok: unchanged behavior from base (rename only); present only when the server configures a hosted gateway.
      ...(hostedGateway ? { [GATEWAY_CODE.cliConfigKey]: hostedGateway } : {}),
    },
    {
      headers: {
        "cache-control": "no-store",
      },
    },
  );
}

/**
 * Keep the CodeRouter data plane on its dedicated host while sending browser
 * sign-in through cmux.com's canonical auth surface. The Stack login code is
 * issued by the same deployment and remains in the CLI confirmation query.
 * Non-production and explicitly configured hosts stay on their own origin.
 */
function cliAuthConfirmationURL(request: Request): string {
  const url = new URL("/handler/cli-auth-confirm", request.url);
  if (
    url.protocol === "https:" &&
    PRODUCTION_CODEROUTER_HOSTS.has(url.hostname)
  ) {
    url.hostname = "cmux.com";
    url.port = "";
  }
  return url.toString();
}

function unavailableResponse(): Response {
  return Response.json(
    { error: "cli_auth_unavailable" },
    {
      status: 503,
      headers: { "cache-control": "no-store" },
    },
  );
}
