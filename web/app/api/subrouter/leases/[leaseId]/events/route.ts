import { readBoundedJsonRecord } from "../../../../../../services/gateway/boundedJson";
import { resolveGatewayRequestContext } from "../../../../../../services/gateway/requestContext";
import { gatewayErrorResponse } from "../../../../../../services/gateway/routeHelpers";
import type { GatewayCredentialLeaseOutcome } from "../../../../../../services/gateway/types";
import { jsonResponse } from "../../../../../../services/vms/routeHelpers";


type RouteContext = {
  readonly params: Promise<{ readonly leaseId: string }>;
};

const outcomes = new Set<GatewayCredentialLeaseOutcome>([
  "success",
  "unauthorized",
  "rate_limited",
  "provider_error",
]);
const MAX_REQUEST_BYTES = 4 * 1024;

export async function POST(
  request: Request,
  routeContext: RouteContext,
): Promise<Response> {
  const { leaseId: rawLeaseId } = await routeContext.params;
  const leaseId = rawLeaseId.trim();
  if (!leaseId || leaseId.length > 200) {
    return jsonResponse({ error: "invalid_request" }, 400);
  }

  const resolved = await resolveGatewayRequestContext(request);
  if (!resolved.ok) return resolved.response;
  const context = resolved.value;

  const parsed = await readBoundedJsonRecord(request, MAX_REQUEST_BYTES);
  if (!parsed.ok) {
    return jsonResponse({ error: "invalid_request" }, parsed.status);
  }
  const body = parsed.value;
  if (!outcomes.has(body.outcome as GatewayCredentialLeaseOutcome)) {
    return jsonResponse({ error: "invalid_request" }, 400);
  }
  const statusCode = body.statusCode;
  if (
    statusCode !== undefined &&
    (typeof statusCode !== "number" ||
      !Number.isInteger(statusCode) ||
      statusCode < 100 ||
      statusCode > 599)
  ) {
    return jsonResponse({ error: "invalid_request" }, 400);
  }

  try {
    const tenant = await context.client.exchangeTeam(
      context.accessToken,
      context.team,
    );
    const result = await context.client.reportCredentialLease(
      tenant.tenantKey,
      leaseId,
      {
        outcome: body.outcome as GatewayCredentialLeaseOutcome,
        ...(typeof statusCode === "number" ? { statusCode } : {}),
      },
    );
    return jsonResponse(result);
  } catch (error) {
    return gatewayErrorResponse(error);
  }
}
