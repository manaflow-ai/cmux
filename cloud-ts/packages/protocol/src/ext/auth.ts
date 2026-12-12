// Accounts, teams, sessions, API tokens and CLI sign-in. This area is HTTP only (no Ext
// messages); the types below are the request and response bodies of its routes.

export const ns = "auth";

/** Header naming the team a request acts in. Without it: the session's or token's team. */
export const TEAM_HEADER = "x-cmux-team";
/** WebSocket subprotocol prefixes: `team.<id>` picks the team, `ticket.<t>` carries a live ticket. */
export const TEAM_SUBPROTOCOL = "team.";
export const TICKET_SUBPROTOCOL = "ticket.";
/** API tokens start with this, so a leaked one is easy to spot and to scan for. */
export const TOKEN_PREFIX = "cmux_pat_";

export type Role = "admin" | "member";

export type User = { id: string; email: string | null; name: string | null; emailVerified: boolean; createdAt: number };
export type Team = { id: string; name: string; personal: boolean; createdAt: number };
export type TeamWithRole = Team & { role: Role };
export type Member = { userId: string; email: string | null; name: string | null; role: Role; joinedAt: number };
export type Invite = { email: string; role: Role; invitedBy: string; createdAt: number };

/** GET /v1/auth/me */
export type Me = { user: User; team: TeamWithRole; teams: TeamWithRole[]; via: "session" | "token" | "jwt" };

/** POST /v1/auth/signup, POST /v1/auth/login. The answer also sets the session cookie. */
export type SignupRequest = { email: string; password: string; name?: string };
export type LoginRequest = { email: string; password: string };
export type SessionResponse = { user: User; team: TeamWithRole };

/** POST /v1/auth/team: switch the web session to another team the person belongs to. */
export type SwitchTeamRequest = { teamId: string };

/** POST /v1/teams, POST /v1/teams/:id */
export type CreateTeamRequest = { name: string };
/** POST /v1/teams/:id/members: by user id, or by an email the identity provider verified. */
export type AddMemberRequest = { userId?: string; email?: string; role?: Role };
export type AddMemberResponse = { member?: Member; invite?: Invite };
/** POST /v1/teams/:id/members/:userId */
export type SetRoleRequest = { role: Role };

/** An API token as listed: never the secret, only how it starts. */
export type ApiToken = {
  id: string;
  name: string;
  teamId: string;
  hint: string;
  createdAt: number;
  lastUsedAt: number | null;
  expiresAt: number | null;
};
/** POST /v1/tokens. `token` is shown once. */
export type CreateTokenRequest = { name?: string; expiresInDays?: number | null };
export type CreateTokenResponse = { token: string; info: ApiToken };

/** POST /v1/auth/device: the CLI asks for a code. */
export type DeviceStartRequest = { clientName?: string };
export type DeviceStartResponse = {
  deviceCode: string; // secret; the CLI polls with it
  userCode: string; // shown to the person, e.g. "BCDF-GHJK"
  verificationUrl: string; // open in a browser to approve
  intervalSec: number;
  expiresInSec: number;
};
/** GET /v1/auth/device/:userCode: what the approval page shows. */
export type DeviceInfo = { userCode: string; clientName: string | null; status: DeviceStatus; createdAt: number; expiresAt: number };
export type DeviceStatus = "pending" | "approved" | "denied" | "done";
/** POST /v1/auth/device/approve, POST /v1/auth/device/deny */
export type DeviceDecisionRequest = { userCode: string; teamId?: string };
/** POST /v1/auth/device/token: 200 with the token once approved; else 400 with one of these errors. */
export type DevicePollRequest = { deviceCode: string };
export type DevicePollError = "authorization_pending" | "access_denied" | "expired_token";
export type DevicePollResponse = { token: string; user: User; team: TeamWithRole };

/** POST /v1/auth/ticket: a single-use, short-lived credential for opening /v1/live from a browser. */
export type TicketResponse = { ticket: string; expiresInSec: number };
