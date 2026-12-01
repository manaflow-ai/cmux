import {
  jsonResponse,
} from "../../../../services/platform/routeHelpers";
import { readModelPoolAccountInput } from "../../../../services/modelPool/accountInput";
import {
  modelPoolErrorResponse,
} from "../../../../services/modelPool/routeHelpers";
import { resolveModelPoolRequestContext } from "../../../../services/modelPool/requestContext";
import { captureCoderouterEvent } from "../../../../services/coderouter/analytics";
import { isCoderouterViewOpenRequest } from "../../../../services/coderouter/viewAnalytics";


export async function GET(request: Request): Promise<Response> {
  const resolved = await resolveModelPoolRequestContext(request);
  if (!resolved.ok) return resolved.response;
  const context = resolved.value;

  try {
    const tenant = await context.client.exchangeTeam(context.accessToken, context.team);
    const accounts = await context.client.listAccounts(tenant.tenantKey);
    // The macOS accounts client polls this route; only an opened view counts.
    if (isCoderouterViewOpenRequest(request)) {
      captureCoderouterEvent({
        event: "coderouter_account_status_viewed",
        teamId: context.team.teamId,
        properties: {
          source: "legacy_dashboard",
          account_count: accounts.length,
          account_error_count: 0,
        },
      });
    }
    return jsonResponse({ teamId: context.team.teamId, accounts });
  } catch (err) {
    return modelPoolErrorResponse(err);
  }
}

export async function POST(request: Request): Promise<Response> {
  const resolved = await resolveModelPoolRequestContext(request);
  if (!resolved.ok) return resolved.response;
  const context = resolved.value;

  const input = await readModelPoolAccountInput(request);
  if (!input.ok) {
    return jsonResponse({ error: "invalid_request" }, input.status);
  }
  try {
    const tenant = await context.client.exchangeTeam(context.accessToken, context.team);
    const account = await context.client.createAccount(
      tenant.tenantKey,
      input.value,
    );
    captureCoderouterEvent({
      event: "coderouter_account_added",
      userId: context.user.id,
      teamId: context.team.teamId,
      properties: {
        provider: input.value.provider,
        source: "legacy_dashboard",
        already_exists: false,
      },
    });
    return jsonResponse({ teamId: context.team.teamId, account });
  } catch (err) {
    return modelPoolErrorResponse(err);
  }
}
