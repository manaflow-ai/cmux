import {
  browserMutationOriginAllowed,
  jsonResponse,
  parseBearer,
  requestedVmTeamIdFromRequest,
  requiresBrowserMutationProtection,
} from "../vms/routeHelpers";
import {
  isGatewayAuthorizationError,
  unauthorized,
  verifyGatewayRequest,
  withGatewayAuthorizationDeadline,
  type AuthedUser,
  parseNativeStackTokens,
} from "../vms/auth";
import { getStackServerApp } from "../../app/lib/stack";
import { withStackAuthSpan } from "../auth/stackTelemetry";
import {
  createHostedGatewayClient,
  type HostedGatewayClient,
} from "./hostedClient";
import { hostedGatewayCutoverReadyForTeam } from "./cutover";
import {
  resolveTeam,
  serviceUnavailableResponse,
} from "./routeHelpers";
import { GATEWAY_CODE } from "@/services/gateway/wireNames";

export type GatewayRequestContext = {
  readonly user: AuthedUser;
  readonly team: {
    readonly teamId: string;
    readonly teamName: string;
    readonly use: boolean;
    readonly manageAccounts: boolean;
  };
  readonly accessToken: string;
  readonly client: HostedGatewayClient;
};

export async function resolveGatewayRequestContext(
  request: Request,
  options: {
    readonly allowCookie?: boolean;
  } = {},
): Promise<
  | { readonly ok: true; readonly value: GatewayRequestContext }
  | { readonly ok: false; readonly response: Response }
> {
  try {
    return await withGatewayAuthorizationDeadline(async (signal) => {
      const requestedTeamId = requestedVmTeamIdFromRequest(request);
      const user = await verifyGatewayRequest(request, signal, {
        requestedTeamId,
        allowCookie: options.allowCookie ?? true,
      });
      if (!user) return { ok: false, response: unauthorized() };

      const bearer = parseBearer(request);
      if (
        requiresBrowserMutationProtection(request.method, bearer) &&
        !browserMutationOriginAllowed(request)
      ) {
        return {
          ok: false,
          response: jsonResponse({ error: "forbidden" }, 403),
        };
      }

      // Membership is the only requirement; resolveTeam already rejected
      // non-members with team_not_found.
      const team = resolveTeam(request, user);
      if (!team.ok) return team;

      let hostedCutoverReady: boolean;
      try {
        hostedCutoverReady = await hostedGatewayCutoverReadyForTeam(
          team.teamId,
        );
      } catch (error) {
        console.error("Account gateway cutover state unavailable", {
          errorType: error instanceof Error ? error.name : typeof error,
        });
        return {
          ok: false,
          response: serviceUnavailableResponse(),
        };
      }
      if (!hostedCutoverReady) {
        return {
          ok: false,
          response: jsonResponse(
            { error: GATEWAY_CODE.migrationPending },
            503,
          ),
        };
      }

      const client = createHostedGatewayClient();
      if (!client.tenantControlConfigured) {
        return {
          ok: false,
          response: serviceUnavailableResponse(),
        };
      }

      const nativeTokens = parseNativeStackTokens(request);
      const tokenStore = nativeTokens ?? {
        headers: {
          get: (name: string): string | null => request.headers.get(name),
        },
      };
      // Stack may refresh a native session while verifying it. Forward the
      // authoritative token instead of the possibly stale request header.
      let accessToken: string | null | undefined;
      try {
        const authoritativeTokens = await withStackAuthSpan(
          "get_auth_json",
          () => getStackServerApp().getAuthJson({ tokenStore }),
          { "cmux.auth.flow": GATEWAY_CODE.authFlow },
        );
        accessToken = authoritativeTokens?.accessToken;
      } catch (error) {
        console.error("Account gateway Stack token refresh unavailable", {
          errorType: error instanceof Error ? error.name : typeof error,
        });
        return {
          ok: false,
          response: serviceUnavailableResponse(),
        };
      }
      if (!accessToken) {
        return {
          ok: false,
          response: unauthorized(),
        };
      }

      return {
        ok: true,
        value: {
          user,
          team,
          accessToken,
          client,
        },
      };
    });
  } catch (error) {
    if (isGatewayAuthorizationError(error)) {
      console.error("Account gateway authorization unavailable", {
        errorType: error.name,
      });
      return {
        ok: false,
        response: serviceUnavailableResponse(),
      };
    }
    throw error;
  }
}
