import {
  browserMutationOriginAllowed,
  jsonResponse,
  parseBearer,
  requestedTeamIdFromRequest,
  requiresBrowserMutationProtection,
} from "../platform/routeHelpers";
import {
  isModelPoolAuthorizationError,
  unauthorized,
  verifyModelPoolRequest,
  withModelPoolAuthorizationDeadline,
  type AuthedUser,
  parseNativeStackTokens,
} from "../platform/auth";
import { getStackServerApp } from "../../app/lib/stack";
import { withStackAuthSpan } from "../auth/stackTelemetry";
import {
  createHostedModelPoolClient,
  type HostedModelPoolClient,
} from "./hostedClient";
import { hostedModelPoolCutoverReadyForTeam } from "./cutover";
import {
  resolveTeam,
  serviceUnavailableResponse,
} from "./routeHelpers";

export type ModelPoolRequestContext = {
  readonly user: AuthedUser;
  readonly team: {
    readonly teamId: string;
    readonly teamName: string;
    readonly use: boolean;
    readonly manageAccounts: boolean;
  };
  readonly accessToken: string;
  readonly client: HostedModelPoolClient;
};

export async function resolveModelPoolRequestContext(
  request: Request,
  options: {
    readonly allowCookie?: boolean;
  } = {},
): Promise<
  | { readonly ok: true; readonly value: ModelPoolRequestContext }
  | { readonly ok: false; readonly response: Response }
> {
  try {
    return await withModelPoolAuthorizationDeadline(async (signal) => {
      const requestedTeamId = requestedTeamIdFromRequest(request);
      const user = await verifyModelPoolRequest(request, signal, {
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
        hostedCutoverReady = await hostedModelPoolCutoverReadyForTeam(
          team.teamId,
        );
      } catch (error) {
        console.error("Model pool gateway cutover state unavailable", {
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
            { error: "subrouter_migration_pending" },
            503,
          ),
        };
      }

      const client = createHostedModelPoolClient();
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
          { "cmux.auth.flow": "model_pool_request" },
        );
        accessToken = authoritativeTokens?.accessToken;
      } catch (error) {
        console.error("Model pool gateway Stack token refresh unavailable", {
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
    if (isModelPoolAuthorizationError(error)) {
      console.error("Model pool gateway authorization unavailable", {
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
