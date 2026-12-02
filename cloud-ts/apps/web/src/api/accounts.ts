import type { Principal } from "@cloud-ts/protocol";
import { del, get, patch, post } from "./http.ts";

// Accounts, teams, sign-in and API tokens. Owned by the accounts workstream; `GET /v1/me` is
// in the core today (principal only), the rest answer 404 until that workstream merges.
//
// Expected routes:
//   GET    /v1/me                          -> Me (core gives { principal } only)
//   PATCH  /v1/me                          { name } -> Me
//   GET    /v1/auth/providers              -> { providers: AuthProvider[] }   (public)
//   POST   /v1/auth/logout                 -> { ok }
//   PATCH  /v1/teams/:id                   { name } -> { team }
//   GET    /v1/teams/:id/members           -> { members: Member[], invites: Invite[] }
//   POST   /v1/teams/:id/invites           { email, role } -> { invite }
//   DELETE /v1/teams/:id/invites/:inviteId -> { ok }
//   PATCH  /v1/teams/:id/members/:userId   { role } -> { member }
//   DELETE /v1/teams/:id/members/:userId   -> { ok }
//   GET    /v1/tokens                      -> { tokens: ApiToken[] }
//   POST   /v1/tokens                      { name } -> { token: ApiToken, secret }  (secret shown once)
//   DELETE /v1/tokens/:id                  -> { ok }

export type User = { id: string; email?: string; name?: string; avatarUrl?: string };
export type Team = { id: string; name: string; slug?: string; role?: "admin" | "member" };
export type Me = { principal: Principal | null; user?: User; team?: Team; teams?: Team[] };
export type AuthProvider = { id: string; label: string; url: string };
export type Member = { userId: string; email?: string; name?: string; role: "admin" | "member"; joinedAt?: number };
export type Invite = { id: string; email: string; role: "admin" | "member"; createdAt: number };
export type ApiToken = { id: string; name: string; prefix?: string; createdAt: number; lastUsedAt?: number | null };

export const me = () => get<Me>("/v1/me");
export const updateMe = (b: { name: string }) => patch<Me>("/v1/me", b);
export const authProviders = () => get<{ providers: AuthProvider[] }>("/v1/auth/providers");
export const logout = () => post<{ ok: boolean }>("/v1/auth/logout");
export const renameTeam = (id: string, name: string) => patch<{ team: Team }>(`/v1/teams/${id}`, { name });
export const members = (teamId: string) => get<{ members: Member[]; invites?: Invite[] }>(`/v1/teams/${teamId}/members`);
export const invite = (teamId: string, email: string, role: Member["role"]) => post<{ invite: Invite }>(`/v1/teams/${teamId}/invites`, { email, role });
export const revokeInvite = (teamId: string, id: string) => del<{ ok: boolean }>(`/v1/teams/${teamId}/invites/${id}`);
export const setRole = (teamId: string, userId: string, role: Member["role"]) => patch<{ member: Member }>(`/v1/teams/${teamId}/members/${userId}`, { role });
export const removeMember = (teamId: string, userId: string) => del<{ ok: boolean }>(`/v1/teams/${teamId}/members/${userId}`);
export const tokens = () => get<{ tokens: ApiToken[] }>("/v1/tokens");
export const createToken = (name: string) => post<{ token: ApiToken; secret: string }>("/v1/tokens", { name });
export const revokeToken = (id: string) => del<{ ok: boolean }>(`/v1/tokens/${id}`);
