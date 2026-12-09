import type { Principal } from "@cloud-ts/protocol";
import type * as A from "@cloud-ts/protocol/ext/auth";
import { del, get, post, type Result } from "./http.ts";

// Accounts, teams, sign-in and API tokens (server/control/src/features/accounts.ts; bodies in
// packages/protocol/src/ext/auth.ts). `GET /v1/me` is the core's and is always there.
//
// Routes:
//   GET    /v1/me                             -> { principal }                (core)
//   GET    /v1/auth/config                    -> AuthConfig                   (public)
//   POST   /v1/auth/signup                    { email, password, name? } -> { user, team }  (sets the session cookie)
//   POST   /v1/auth/login                     { email, password } -> { user, team }         (sets the session cookie)
//   POST   /v1/auth/logout                    -> { ok }
//   GET    /v1/auth/me                        -> Me { user, team, teams, via }
//   POST   /v1/auth/team                      { teamId } -> { team }          (switch the session's team)
//   GET    /v1/teams                          -> { teams }
//   POST   /v1/teams                          { name } -> { team }
//   POST   /v1/teams/:id                      { name } -> { team }            (rename)
//   GET    /v1/teams/:id/members              -> { members, invites }
//   POST   /v1/teams/:id/members              { userId? | email?, role? } -> { member? | invite? }
//   POST   /v1/teams/:id/members/:userId      { role } -> { ok }
//   DELETE /v1/teams/:id/members/:userId      -> { ok }
//   DELETE /v1/teams/:id/invites/:email       -> { ok }
//   GET    /v1/tokens                         -> { tokens: ApiToken[] }
//   POST   /v1/tokens                         { name?, expiresInDays? } -> { token, info }  (token shown once)
//   DELETE /v1/tokens/:id                     -> { ok }
//
// A server whose caller has no account (a local server with no sign-in, or the operator token)
// answers the account routes 403 "sign in with an account"; a server built without the feature
// answers a plain 404. `me()` covers both: the core principal alone.

export type { ApiToken, Invite, Member, Role, TeamWithRole, User } from "@cloud-ts/protocol/ext/auth";
export type AuthConfig = { signup: boolean; password: boolean; jwt: boolean };
/** Who this browser acts as. `user`, `team` and `teams` are set when the caller has an account. */
export type Me = { principal: Principal | null } & Partial<A.Me>;

export async function me(): Promise<Result<Me>> {
  const [core, account] = await Promise.all([get<{ principal: Principal | null }>("/v1/me"), get<A.Me>("/v1/auth/me")]);
  if (!core.ok) return core;
  return { ok: true, data: account.ok ? { principal: core.data.principal, ...account.data } : { principal: core.data.principal } };
}

export const authConfig = () => get<AuthConfig>("/v1/auth/config");
export const login = (b: A.LoginRequest) => post<A.SessionResponse>("/v1/auth/login", b);
export const signup = (b: A.SignupRequest) => post<A.SessionResponse>("/v1/auth/signup", b);
export const logout = () => post<{ ok: boolean }>("/v1/auth/logout");
export const switchTeam = (teamId: string) => post<{ team: A.TeamWithRole }>("/v1/auth/team", { teamId } satisfies A.SwitchTeamRequest);

export const teams = () => get<{ teams: A.TeamWithRole[] }>("/v1/teams");
export const createTeam = (name: string) => post<{ team: A.TeamWithRole }>("/v1/teams", { name } satisfies A.CreateTeamRequest);
export const renameTeam = (id: string, name: string) => post<{ team: A.TeamWithRole }>(`/v1/teams/${id}`, { name } satisfies A.CreateTeamRequest);
export const members = (teamId: string) => get<{ members: A.Member[]; invites: A.Invite[] }>(`/v1/teams/${teamId}/members`);
/** Adds the account with that (verified) email to the team, or leaves an invite for it. */
export const invite = (teamId: string, email: string, role: A.Role) => post<A.AddMemberResponse>(`/v1/teams/${teamId}/members`, { email, role } satisfies A.AddMemberRequest);
export const revokeInvite = (teamId: string, email: string) => del<{ ok: boolean }>(`/v1/teams/${teamId}/invites/${encodeURIComponent(email)}`);
export const setRole = (teamId: string, userId: string, role: A.Role) => post<{ ok: boolean }>(`/v1/teams/${teamId}/members/${userId}`, { role } satisfies A.SetRoleRequest);
export const removeMember = (teamId: string, userId: string) => del<{ ok: boolean }>(`/v1/teams/${teamId}/members/${userId}`);

export const tokens = () => get<{ tokens: A.ApiToken[] }>("/v1/tokens");
export const createToken = (name: string) => post<A.CreateTokenResponse>("/v1/tokens", { name } satisfies A.CreateTokenRequest);
export const revokeToken = (id: string) => del<{ ok: boolean }>(`/v1/tokens/${id}`);
