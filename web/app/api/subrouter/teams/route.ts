import {
  authenticateRequestRouteToken,
  ROUTE_TOKEN_HEADER,
  VM_AUTHORIZATION_HEADER,
  VM_ID_HEADER,
} from "../../../../services/coderouter/routeTokenAuth";
import {
  browserMutationOriginAllowed,
  jsonResponse,
  parseBearer,
  requiresBrowserMutationProtection,
} from "../../../../services/platform/routeHelpers";
import {
  isModelPoolAuthorizationError,
  unauthorized,
  verifyModelPoolRequest,
  withModelPoolAuthorizationDeadline,
  type AuthedUser,
} from "../../../../services/platform/auth";
import {
  authorizedModelPoolTeams,
  serviceUnavailableResponse,
} from "../../../../services/modelPool/routeHelpers";
import { captureCoderouterEvent } from "../../../../services/coderouter/analytics";
import { isCoderouterViewOpenRequest } from "../../../../services/coderouter/viewAnalytics";
import { reportError } from "../../../../services/observability/report";
import { getStackServerApp } from "../../../lib/stack";
import {
  billingCatalogTeams,
  type TeamCatalogBilling,
} from "../../../../services/billing/teamCatalog";
import type { AuthorizedModelPoolTeam } from "../../../../services/modelPool/routeHelpers";

type CatalogTeam = AuthorizedModelPoolTeam & Partial<TeamCatalogBilling>;


export async function GET(request: Request): Promise<Response> {
  return organizationsGet(request, (user) => billingCatalogTeams(user, (userId) => getStackServerApp().getUser(userId)));
}

/** Create a Stack Auth team for the authenticated user and return its summary. */
export async function POST(request: Request): Promise<Response> {
  if (
    requiresBrowserMutationProtection(request.method, parseBearer(request)) &&
    !browserMutationOriginAllowed(request)
  ) return jsonResponse({ error: "forbidden" }, 403);
  try {
    return await withModelPoolAuthorizationDeadline(async (signal) => {
      const user = await verifyModelPoolRequest(request, signal, {
        allowCookie: true,
        listAllTeams: true,
      });
      if (!user) return unauthorized();

      const payload = await request.json().catch(() => null) as { displayName?: unknown } | null;
      const displayName = typeof payload?.displayName === "string"
        ? payload.displayName.trim()
        : "";
      if (!displayName || displayName.length > 120) {
        return jsonResponse({ error: "invalid_team_name" }, 400);
      }

      const team = await getStackServerApp().createTeam({
        displayName,
        creatorUserId: user.id,
      });
      const stackUser = await getStackServerApp().getUser(user.id);
      if (!stackUser) return unauthorized();
      await stackUser.update({ selectedTeamId: team.id });
      return jsonResponse({
        team: { id: team.id, name: team.displayName },
        selectedTeamId: team.id,
      }, 201);
    });
  } catch (error) {
    if (isModelPoolAuthorizationError(error)) {
      return authorizationUnavailableResponse(error, "create_team");
    }
    throw error;
  }
}

/** Persist the selected member team in Stack Auth for browser clients. */
export async function PATCH(request: Request): Promise<Response> {
  if (
    requiresBrowserMutationProtection(request.method, parseBearer(request)) &&
    !browserMutationOriginAllowed(request)
  ) return jsonResponse({ error: "forbidden" }, 403);
  try {
    return await withModelPoolAuthorizationDeadline(async (signal) => {
      const payload = await request.json().catch(() => null) as { teamId?: unknown } | null;
      const teamId = typeof payload?.teamId === "string"
        ? payload.teamId.trim()
        : "";
      const user = await verifyModelPoolRequest(request, signal, {
        allowCookie: true,
        // Selection only needs to authorize the requested team. Listing the
        // caller's complete membership adds a paginated Stack round trip
        // to every switch, which is especially visible on the first request.
        requestedTeamId: teamId,
      });
      if (!user) return unauthorized();

      if (!teamId || (!user.teamIds.includes(teamId) && teamId !== user.id)) {
        return jsonResponse({ error: "team_not_found" }, 403);
      }

      const stackUser = await getStackServerApp().getUser(user.id);
      if (!stackUser) return unauthorized();
      await stackUser.update({ selectedTeamId: teamId });
      return jsonResponse({ selectedTeamId: teamId });
    });
  } catch (error) {
    if (isModelPoolAuthorizationError(error)) {
      return authorizationUnavailableResponse(error, "select_team");
    }
    throw error;
  }
}

export async function organizationsGet(request: Request,
  listTeams: (user: AuthedUser, signal: AbortSignal) => readonly CatalogTeam[] | Promise<readonly CatalogTeam[]> = authorizedModelPoolTeams,
  authenticate: typeof authenticateRequestRouteToken = authenticateRequestRouteToken,
): Promise<Response> {
  if (
    request.headers.has(VM_AUTHORIZATION_HEADER) ||
    request.headers.has(VM_ID_HEADER) ||
    request.headers.has(ROUTE_TOKEN_HEADER)
  ) {
    const auth = await authenticate(request);
    if (!auth.ok) return jsonResponse({ error: auth.reason }, 401);
    if (!auth.identity.vmId || auth.identity.machine === "chatmux") return jsonResponse({ error: "vm_bound_token_required" }, 403);
    return jsonResponse({ selectedTeamId: auth.identity.teamId, fixed: true,
      teams: [{ id: auth.identity.teamId, name: auth.identity.teamId, personal: auth.identity.teamId === auth.identity.stackUserId,
        permissions: { use: true, manageAccounts: false } }] });
  }
  try {
    return await withModelPoolAuthorizationDeadline(async (signal) => {
      const user = await verifyModelPoolRequest(request, signal, {
        allowCookie: true,
        listAllTeams: true,
      });
      if (!user) return unauthorized();

      const authorized = await listTeams(user, signal);
      let selectedTeamId: string | null = null;
      let stackSelectedTeamId: string | null = null;
      const teams = [];
      for (const team of authorized) {
        if (team.teamId === user.selectedTeamId) {
          stackSelectedTeamId = user.selectedTeamId;
        }
        teams.push({
          id: team.teamId,
          name: team.teamName,
          personal: team.personal,
          permissions: {
            use: team.use,
            manageAccounts: team.manageAccounts,
          },
          ...catalogBillingFields(team),
        });
      }
      selectedTeamId ??= stackSelectedTeamId;
      // Every native auth refresh reads this catalog; only an opened
      // organization picker counts as a view.
      if (isCoderouterViewOpenRequest(request)) {
        captureCoderouterEvent({
          event: "coderouter_organization_catalog_viewed",
          ...(selectedTeamId ? { teamId: selectedTeamId } : {}),
          properties: {
            organization_count: teams.length,
            has_selected_organization: selectedTeamId !== null,
          },
        });
      }
      return jsonResponse({ selectedTeamId, teams });
    });
  } catch (error) {
    if (isModelPoolAuthorizationError(error)) {
      return authorizationUnavailableResponse(error, "list_organizations");
    }
    throw error;
  }
}

/** Report a Stack authorization failure (deadline, outage, or misconfiguration)
 * and answer 503. One Sentry issue per operation and error class, linked to
 * the request's trace. */
function authorizationUnavailableResponse(
  error: Error,
  operation: "create_team" | "select_team" | "list_organizations",
): Response {
  reportError(error, {
    subsystem: "coderouter",
    operation,
    errorType: error.name,
  }, {
    fingerprint: ["model-pool-teams-authorization-unavailable", operation, error.name],
    tags: { subsystem: "coderouter", operation },
  });
  return serviceUnavailableResponse();
}

/** Billing fields ride along only when the catalog source computed them. */
function catalogBillingFields(team: CatalogTeam): Partial<TeamCatalogBilling> {
  if (team.role === undefined) return {};
  return {
    planId: team.planId ?? null,
    seats: team.seats ?? null,
    role: team.role,
    canManageBilling: team.canManageBilling ?? false,
  };
}
