import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import type { Principal } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type * as A from "@cloud-ts/protocol/ext/auth";
import { TEAM_HEADER, TEAM_SUBPROTOCOL, TICKET_SUBPROTOCOL, TOKEN_PREFIX } from "@cloud-ts/protocol/ext/auth";
import type { SqlDb } from "../sql.ts";
import { JwtVerifier, type JwtClaims, type JwtProvider, looksLikeJwt, providersFromEnv } from "./accounts-jwt.ts";
import type { Feature, FeatureCtx, RequestCtx, RouteHandler, RouteRequest, Routes } from "./types.ts";

// Accounts, teams, web sessions, API tokens and CLI device sign-in. Everything a request can
// act as comes out of `authenticate` as a Principal {userId, teamId, role}; the core scopes
// threads, machines and live subscriptions by that team.
//
// Four credentials, tried in this order:
//   1. a live ticket (`ticket.<t>` subprotocol or ?ticket=): single use, for opening /v1/live
//   2. `Authorization: Bearer cmux_pat_…` (or ?token=): an API token, bound to one team
//   3. `Authorization: Bearer <JWT>` from a configured identity provider (JWKS, issuer, audience)
//   4. the session cookie
// The team is the token's or session's own, or the one named by `x-cmux-team` / the
// `team.<id>` subprotocol; membership and role are read from the database on every request,
// never from the credential.

const COOKIE = "cloud_ts_session";
const SESSION_MS = 30 * 24 * 3600_000;
const DEVICE_MS = 15 * 60_000;
const DEVICE_INTERVAL_S = 2;
const TICKET_MS = 30_000;
const TOKEN_DAYS = 90;
const PBKDF2_ITERS = 100_000;
const USER_CODE_ALPHABET = "BCDFGHJKLMNPQRSTVWXZ"; // no vowels (no words), no look-alikes

type Via = "session" | "token" | "jwt";
type UserRow = { id: string; email: string | null; name: string | null; external_id: string | null; email_verified: number; password_hash: string | null; created_at: number };
type TeamRow = { id: string; name: string; external_id: string | null; personal_of: string | null; created_at: number };
type MemberRow = { team_id: string; user_id: string; role: A.Role; created_at: number };
type SessionRow = { hash: string; id: string; user_id: string; team_id: string; created_at: number; expires_at: number; last_seen_at: number };
type TokenRow = { id: string; hash: string; user_id: string; team_id: string; name: string; hint: string; created_at: number; last_used_at: number | null; expires_at: number | null; revoked_at: number | null };
type DeviceRow = { device_hash: string; user_code: string; client_name: string | null; status: A.DeviceStatus; user_id: string | null; team_id: string | null; created_at: number; expires_at: number };

class HttpError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

const json = (v: unknown, status = 200, headers?: Record<string, string>) => Response.json(v, { status, headers });
const sha = (s: string) => createHash("sha256").update(s).digest("hex");
const secret = (prefix: string) => prefix + randomBytes(32).toString("base64url");
const normEmail = (s: unknown) => (typeof s === "string" ? s.trim().toLowerCase() : "");
const isRole = (r: unknown): r is A.Role => r === "admin" || r === "member";

async function pbkdf2(password: string, salt: Uint8Array<ArrayBuffer>, iterations: number): Promise<Buffer> {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(password), "PBKDF2", false, ["deriveBits"]);
  return Buffer.from(await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt, iterations }, key, 256));
}
async function hashPassword(password: string) {
  const salt = new Uint8Array(randomBytes(16));
  return `pbkdf2-sha256$${PBKDF2_ITERS}$${Buffer.from(salt).toString("base64url")}$${(await pbkdf2(password, salt, PBKDF2_ITERS)).toString("base64url")}`;
}
async function checkPassword(password: string, stored: string | null) {
  // An unknown account still pays for one derivation, so timing does not reveal which emails exist.
  const [, iters, salt, want] = (stored ?? `x$${PBKDF2_ITERS}$AAAAAAAAAAAAAAAAAAAAAA$`).split("$");
  const got = await pbkdf2(password, new Uint8Array(Buffer.from(salt ?? "", "base64url")), Number(iters) || PBKDF2_ITERS);
  const exp = Buffer.from(want ?? "", "base64url");
  return !!stored && exp.length === got.length && timingSafeEqual(got, exp);
}

function userCode() {
  const b = randomBytes(8);
  const c = Array.from(b, (x) => USER_CODE_ALPHABET[x % USER_CODE_ALPHABET.length]).join("");
  return `${c.slice(0, 4)}-${c.slice(4)}`;
}
function normUserCode(s: unknown) {
  const c = String(s ?? "").toUpperCase().replace(/[^A-Z]/g, "");
  return `${c.slice(0, 4)}-${c.slice(4)}`;
}

export type AccountsOpts = {
  /** Identity providers whose JWTs are accepted. Default: from env (see providersFromEnv). */
  providers?: JwtProvider[];
  fetch?: typeof fetch;
  now?: () => number;
};

export function createAccounts(o: AccountsOpts = {}): Feature {
  const now = o.now ?? Date.now;
  let sql!: SqlDb;
  let env: Record<string, string | undefined> = {};
  let verifier: JwtVerifier | null = null;
  let allowedOrigins = new Set<string>();
  const via = new WeakMap<Principal, Via>();
  const tickets = new Map<string, { userId: string; teamId: string; via: Via; exp: number }>();
  const jwtUsers = new Map<string, string>(); // verified JWT -> user id, so provisioning runs once per token
  const loginFails = new Map<string, { n: number; until: number }>();

  // ---------- records ----------

  /** Their terminals that wait for a lost connection to come back (control.ts). */
  let endTerms: (teamId: string, userId: string) => void = () => {};
  const userById = (id: string) => sql.get<UserRow>("SELECT * FROM accounts_users WHERE id = ?", id);
  const teamById = (id: string) => sql.get<TeamRow>("SELECT * FROM accounts_teams WHERE id = ?", id);
  /** A team by our id, or by the id an identity provider knows it under. */
  const teamByAnyId = (id: string) => teamById(id) ?? sql.get<TeamRow>("SELECT * FROM accounts_teams WHERE external_id = ?", id);
  const membership = (teamId: string, userId: string) =>
    sql.get<MemberRow>("SELECT * FROM accounts_members WHERE team_id = ? AND user_id = ?", teamId, userId);
  const personalTeam = (userId: string) => sql.get<TeamRow>("SELECT * FROM accounts_teams WHERE personal_of = ?", userId)!;
  const admins = (teamId: string) =>
    sql.get<{ n: number }>("SELECT COUNT(*) AS n FROM accounts_members WHERE team_id = ? AND role = 'admin'", teamId)!.n;

  const toUser = (u: UserRow): A.User => ({ id: u.id, email: u.email, name: u.name, emailVerified: !!u.email_verified, createdAt: u.created_at });
  const toTeam = (t: TeamRow, role: A.Role): A.TeamWithRole => ({ id: t.id, name: t.name, personal: !!t.personal_of, createdAt: t.created_at, role });
  const toToken = (t: TokenRow): A.ApiToken => ({
    id: t.id,
    name: t.name,
    teamId: t.team_id,
    hint: t.hint,
    createdAt: t.created_at,
    lastUsedAt: t.last_used_at,
    expiresAt: t.expires_at,
  });
  const teamsOf = (userId: string): A.TeamWithRole[] =>
    sql
      .all<TeamRow & { role: A.Role }>(
        "SELECT t.*, m.role AS role FROM accounts_teams t JOIN accounts_members m ON m.team_id = t.id WHERE m.user_id = ? ORDER BY t.created_at, t.rowid",
        userId,
      )
      .map((t) => toTeam(t, t.role));

  function addMember(teamId: string, userId: string, role: A.Role) {
    sql.run("INSERT OR IGNORE INTO accounts_members (team_id, user_id, role, created_at) VALUES (?, ?, ?, ?)", teamId, userId, role, now());
  }

  function createTeam(name: string, owner: string | null, x: { personalOf?: string; externalId?: string } = {}): TeamRow {
    const t: TeamRow = { id: newId("team"), name, external_id: x.externalId ?? null, personal_of: x.personalOf ?? null, created_at: now() };
    sql.run("INSERT INTO accounts_teams (id, name, external_id, personal_of, created_at) VALUES (?, ?, ?, ?, ?)", t.id, t.name, t.external_id, t.personal_of, t.created_at);
    if (owner) addMember(t.id, owner, "admin");
    return t;
  }

  /** A new user always gets a personal team they administer. */
  function createUser(u: Pick<UserRow, "email" | "name" | "external_id" | "email_verified" | "password_hash">): UserRow {
    const row: UserRow = { id: newId("user"), created_at: now(), ...u };
    sql.transaction(() => {
      sql.run(
        "INSERT INTO accounts_users (id, email, name, external_id, email_verified, password_hash, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
        row.id,
        row.email,
        row.name,
        row.external_id,
        row.email_verified,
        row.password_hash,
        row.created_at,
      );
      createTeam("Personal", row.id, { personalOf: row.id });
    });
    return row;
  }

  /** Invites are addressed to an email, so only an email the identity provider verified may claim them. */
  function acceptInvites(u: UserRow) {
    if (!u.email || !u.email_verified) return;
    for (const i of sql.all<{ team_id: string; role: A.Role }>("SELECT team_id, role FROM accounts_invites WHERE email = ?", u.email)) addMember(i.team_id, u.id, i.role);
    sql.run("DELETE FROM accounts_invites WHERE email = ?", u.email);
  }

  /** The user behind an identity provider's token, made on first sight and kept in step with its claims. */
  function userForClaims(c: JwtClaims): UserRow {
    const externalId = `${c.iss}|${c.sub}`;
    const email = normEmail(c.email) || null;
    const verified = c.email_verified === true ? 1 : 0; // only a literal true counts
    const name = typeof c.name === "string" && c.name ? c.name.slice(0, 200) : null;
    let u = sql.get<UserRow>("SELECT * FROM accounts_users WHERE external_id = ?", externalId);
    if (!u) u = createUser({ email, name, external_id: externalId, email_verified: verified, password_hash: null });
    else if (u.email !== email || u.email_verified !== verified || u.name !== name) {
      sql.run("UPDATE accounts_users SET email = ?, email_verified = ?, name = ? WHERE id = ?", email, verified, name, u.id);
      u = { ...u, email, email_verified: verified, name };
    }
    acceptInvites(u);
    return u;
  }

  function newSession(userId: string, teamId: string) {
    const value = secret("cs_");
    const id = newId("sess");
    sql.run(
      "INSERT INTO accounts_sessions (hash, id, user_id, team_id, created_at, expires_at, last_seen_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      sha(value),
      id,
      userId,
      teamId,
      now(),
      now() + SESSION_MS,
      now(),
    );
    return { id, value };
  }

  function mintToken(userId: string, teamId: string, name: string, days: number | null): { token: string; row: TokenRow } {
    const token = secret(TOKEN_PREFIX);
    const row: TokenRow = {
      id: newId("pat"),
      hash: sha(token),
      user_id: userId,
      team_id: teamId,
      name,
      hint: `${token.slice(0, TOKEN_PREFIX.length + 4)}…`,
      created_at: now(),
      last_used_at: null,
      expires_at: days ? now() + days * 86_400_000 : null,
      revoked_at: null,
    };
    sql.run(
      "INSERT INTO accounts_tokens (id, hash, user_id, team_id, name, hint, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
      row.id,
      row.hash,
      row.user_id,
      row.team_id,
      row.name,
      row.hint,
      row.created_at,
      row.expires_at,
    );
    return { token, row };
  }

  // ---------- authenticate ----------

  function principal(userId: string, teamId: string, how: Via, sessionId?: string): Principal | null {
    const m = membership(teamId, userId);
    if (!m) return null;
    const p: Principal = { kind: "user", userId, teamId, role: m.role, ...(sessionId ? { sessionId } : {}) };
    via.set(p, how);
    return p;
  }

  function fromTicket(t: string): Principal | null {
    const k = sha(t);
    const v = tickets.get(k);
    tickets.delete(k);
    return v && v.exp > now() ? principal(v.userId, v.teamId, v.via) : null;
  }

  function fromToken(token: string, wantTeam: string | null): Principal | null {
    const row = sql.get<TokenRow>("SELECT * FROM accounts_tokens WHERE hash = ?", sha(token));
    if (!row || row.revoked_at || (row.expires_at && row.expires_at < now())) return null;
    if (wantTeam && teamByAnyId(wantTeam)?.id !== row.team_id) return null; // a token acts only in its own team
    if (!row.last_used_at || now() - row.last_used_at > 60_000) sql.run("UPDATE accounts_tokens SET last_used_at = ? WHERE id = ?", now(), row.id);
    return principal(row.user_id, row.team_id, "token");
  }

  async function fromJwt(token: string, wantTeam: string | null): Promise<Principal | null> {
    const v = await verifier!.verify(token);
    if (!v || v.claims.is_anonymous === true) return null;
    let userId = jwtUsers.get(token);
    if (!userId || !userById(userId)) {
      userId = userForClaims(v.claims).id;
      if (jwtUsers.size >= 2000) jwtUsers.clear();
      jwtUsers.set(token, userId);
    }
    // A token minted for one team: the provider already checked membership there, so mirror it.
    let bound: TeamRow | null = null;
    const claim = v.provider.teamClaim ? v.claims[v.provider.teamClaim] : undefined;
    if (typeof claim === "string" && claim) {
      // Looked up by the provider's id only: a claim must never name one of our own team ids.
      bound = sql.get<TeamRow>("SELECT * FROM accounts_teams WHERE external_id = ?", claim) ?? createTeam(claim, null, { externalId: claim });
      addMember(bound.id, userId, "member");
    }
    let team = bound ?? personalTeam(userId);
    if (wantTeam) {
      const t = teamByAnyId(wantTeam);
      if (!t || (bound && t.id !== bound.id)) return null;
      team = t;
    }
    return principal(userId, team.id, "jwt");
  }

  function fromSession(value: string, wantTeam: string | null): Principal | null {
    const s = sql.get<SessionRow>("SELECT * FROM accounts_sessions WHERE hash = ?", sha(value));
    if (!s) return null;
    if (s.expires_at < now()) {
      sql.run("DELETE FROM accounts_sessions WHERE hash = ?", s.hash);
      return null;
    }
    if (now() - s.last_seen_at > 60_000) sql.run("UPDATE accounts_sessions SET last_seen_at = ?, expires_at = ? WHERE hash = ?", now(), now() + SESSION_MS, s.hash);
    if (wantTeam) {
      const t = teamByAnyId(wantTeam);
      return t ? principal(s.user_id, t.id, "session", s.id) : null;
    }
    if (!membership(s.team_id, s.user_id)) {
      // Removed from the team the session was in: back to the personal team.
      s.team_id = personalTeam(s.user_id).id;
      sql.run("UPDATE accounts_sessions SET team_id = ? WHERE hash = ?", s.team_id, s.hash);
    }
    return principal(s.user_id, s.team_id, "session", s.id);
  }

  function readCookie(req: Request): string | null {
    for (const part of (req.headers.get("cookie") ?? "").split(";")) {
      const i = part.indexOf("=");
      if (i > 0 && part.slice(0, i).trim() === COOKIE) return part.slice(i + 1).trim();
    }
    return null;
  }

  /**
   * The cookie is ambient, so it only counts for requests our own pages make: a browser
   * names the calling page in Origin on every cross-site POST and WebSocket upgrade.
   */
  function sameOrigin(req: Request, url: URL) {
    const origin = req.headers.get("origin");
    if (!origin) return true;
    if (allowedOrigins.has(origin)) return true;
    try {
      return new URL(origin).host === (req.headers.get("host") ?? url.host);
    } catch {
      return false;
    }
  }

  async function authenticate(req: Request): Promise<Principal | null> {
    const url = new URL(req.url);
    const protos = (req.headers.get("sec-websocket-protocol") ?? "").split(",").map((s) => s.trim());
    const proto = (prefix: string) => protos.find((p) => p.startsWith(prefix))?.slice(prefix.length);
    const wantTeam = req.headers.get(TEAM_HEADER) ?? proto(TEAM_SUBPROTOCOL) ?? url.searchParams.get("team");
    const ticket = proto(TICKET_SUBPROTOCOL) ?? url.searchParams.get("ticket");
    if (ticket) return fromTicket(ticket);
    const bearer = req.headers.get("authorization")?.match(/^Bearer\s+(\S+)$/i)?.[1] ?? url.searchParams.get("token");
    if (bearer) {
      // A presented credential that fails never falls back to the cookie.
      if (bearer.startsWith(TOKEN_PREFIX)) return fromToken(bearer, wantTeam);
      if (verifier && looksLikeJwt(bearer)) return fromJwt(bearer, wantTeam);
      return null; // not ours: the built-in operator token is checked after us
    }
    const cookie = readCookie(req);
    return cookie && sameOrigin(req, url) ? fromSession(cookie, wantTeam) : null;
  }

  // ---------- routes ----------

  function account(rc: RequestCtx) {
    const p = rc.principal;
    const user = p && userById(p.userId);
    const team = p && teamById(p.teamId);
    if (!p || !user || !team) throw new HttpError(403, "sign in with an account");
    return { p, user, team, via: via.get(p) ?? "token" };
  }
  /** Minting credentials and approving a device need the person, not a token acting for them. */
  function person(rc: RequestCtx) {
    const a = account(rc);
    if (a.via === "token") throw new HttpError(403, "an API token cannot do this");
    return a;
  }
  /** A team named in the path: the caller must belong to it (404 otherwise, so ids do not leak). */
  function memberOf(rc: RequestCtx, teamId: string, needAdmin = false) {
    const a = account(rc);
    const team = teamById(teamId);
    const m = team && membership(team.id, a.user.id);
    // An API token is bound to one team; it cannot reach the person's other teams.
    if (!team || !m || (a.via === "token" && team.id !== a.p.teamId)) throw new HttpError(404, "not found");
    if (needAdmin && m.role !== "admin") throw new HttpError(403, "team admins only");
    return { ...a, team, role: m.role };
  }
  const body = async <T>(req: Request) => ((await req.json().catch(() => ({}))) ?? {}) as Partial<T>;

  function cookieHeader(req: Request, value: string, maxAgeS: number) {
    const https = new URL(req.url).protocol === "https:" || req.headers.get("x-forwarded-proto") === "https";
    return { "set-cookie": `${COOKIE}=${value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${maxAgeS}${https ? "; Secure" : ""}` };
  }
  function sessionResponse(req: Request, user: UserRow, team: TeamRow) {
    const s = newSession(user.id, team.id);
    const role = membership(team.id, user.id)!.role;
    return json({ user: toUser(user), team: toTeam(team, role) } satisfies A.SessionResponse, 200, cookieHeader(req, s.value, SESSION_MS / 1000));
  }
  const signupOpen = () => (env.CLOUD_TS_SIGNUP ?? (verifier ? "off" : "open")) === "open";

  function liveDevice(code: string): DeviceRow {
    const d = sql.get<DeviceRow>("SELECT * FROM accounts_device WHERE user_code = ?", normUserCode(code));
    if (!d || d.expires_at < now()) throw new HttpError(404, "no such code, or it expired");
    return d;
  }
  const toDevice = (d: DeviceRow): A.DeviceInfo => ({ userCode: d.user_code, clientName: d.client_name, status: d.status, createdAt: d.created_at, expiresAt: d.expires_at });

  const routes: Record<string, RouteHandler | { public: true; handler: RouteHandler }> = {
    "GET /v1/auth/config": { public: true, handler: () => json({ signup: signupOpen(), password: true, jwt: !!verifier }) },

    "POST /v1/auth/signup": {
      public: true,
      handler: async (req) => {
        if (!signupOpen()) throw new HttpError(403, "sign-up is closed");
        const b = await body<A.SignupRequest>(req);
        const email = normEmail(b.email);
        if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) throw new HttpError(400, "enter an email address");
        if (typeof b.password !== "string" || b.password.length < 8) throw new HttpError(400, "the password needs at least 8 characters");
        const hash = await hashPassword(b.password);
        if (sql.get("SELECT 1 FROM accounts_users WHERE email = ? AND password_hash IS NOT NULL", email)) throw new HttpError(409, "that email already has an account");
        const user = createUser({ email, name: typeof b.name === "string" ? b.name.slice(0, 200) : null, external_id: null, email_verified: 0, password_hash: hash });
        return sessionResponse(req, user, personalTeam(user.id));
      },
    },

    "POST /v1/auth/login": {
      public: true,
      handler: async (req) => {
        const b = await body<A.LoginRequest>(req);
        const email = normEmail(b.email);
        const f = loginFails.get(email);
        if (f && f.until > now() && f.n >= 10) throw new HttpError(429, "too many attempts, try again later");
        const user = sql.get<UserRow>("SELECT * FROM accounts_users WHERE email = ? AND password_hash IS NOT NULL", email);
        if (!(await checkPassword(String(b.password ?? ""), user?.password_hash ?? null)) || !user) {
          if (loginFails.size > 10_000) loginFails.clear();
          loginFails.set(email, f && f.until > now() ? { n: f.n + 1, until: f.until } : { n: 1, until: now() + 15 * 60_000 });
          throw new HttpError(401, "wrong email or password");
        }
        loginFails.delete(email);
        return sessionResponse(req, user, personalTeam(user.id));
      },
    },

    "POST /v1/auth/logout": {
      public: true,
      handler: (req, rc) => {
        const c = readCookie(req);
        if (c && sameOrigin(req, rc.url)) sql.run("DELETE FROM accounts_sessions WHERE hash = ?", sha(c));
        return json({ ok: true }, 200, cookieHeader(req, "", 0));
      },
    },

    /** Trade an identity provider's token for a web session (the app opening the web app signed in). */
    "POST /v1/auth/session": (req, rc) => {
      const a = account(rc);
      if (a.via !== "jwt") throw new HttpError(403, "needs an identity provider token");
      return sessionResponse(req, a.user, a.team);
    },

    "GET /v1/auth/me": (_req, rc) => {
      const a = account(rc);
      return json({ user: toUser(a.user), team: toTeam(a.team, a.p.role), teams: teamsOf(a.user.id), via: a.via } satisfies A.Me);
    },

    "POST /v1/auth/team": async (req, rc) => {
      const a = account(rc);
      if (!a.p.sessionId) throw new HttpError(400, "only a web session has a team to switch; send x-cmux-team instead");
      const t = teamByAnyId(String((await body<A.SwitchTeamRequest>(req)).teamId ?? ""));
      const m = t && membership(t.id, a.user.id);
      if (!t || !m) throw new HttpError(404, "not found");
      sql.run("UPDATE accounts_sessions SET team_id = ? WHERE id = ?", t.id, a.p.sessionId);
      return json({ team: toTeam(t, m.role) });
    },

    "GET /v1/auth/sessions": (_req, rc) => {
      const a = account(rc);
      const rows = sql.all<SessionRow>("SELECT * FROM accounts_sessions WHERE user_id = ? AND expires_at > ? ORDER BY created_at DESC", a.user.id, now());
      return json({ sessions: rows.map((s) => ({ id: s.id, teamId: s.team_id, createdAt: s.created_at, lastSeenAt: s.last_seen_at, current: s.id === a.p.sessionId })) });
    },
    "DELETE /v1/auth/sessions/:id": (req, rc) => {
      sql.run("DELETE FROM accounts_sessions WHERE id = ? AND user_id = ?", req.params.id!, person(rc).user.id);
      return json({ ok: true });
    },

    "POST /v1/auth/ticket": (_req, rc) => {
      const a = account(rc);
      const ticket = secret("tk_");
      for (const [k, v] of tickets) if (v.exp < now()) tickets.delete(k);
      tickets.set(sha(ticket), { userId: a.user.id, teamId: a.team.id, via: a.via, exp: now() + TICKET_MS });
      return json({ ticket, expiresInSec: TICKET_MS / 1000 } satisfies A.TicketResponse);
    },

    // ----- teams -----

    "GET /v1/teams": (_req, rc) => {
      const a = account(rc);
      const all = teamsOf(a.user.id);
      return json({ teams: a.via === "token" ? all.filter((t) => t.id === a.p.teamId) : all });
    },
    "POST /v1/teams": async (req, rc) => {
      const a = person(rc);
      const name = String((await body<A.CreateTeamRequest>(req)).name ?? "").trim().slice(0, 100);
      if (!name) throw new HttpError(400, "the team needs a name");
      return json({ team: toTeam(createTeam(name, a.user.id), "admin") });
    },
    "POST /v1/teams/:id": async (req, rc) => {
      const a = memberOf(rc, req.params.id!, true);
      const name = String((await body<A.CreateTeamRequest>(req)).name ?? "").trim().slice(0, 100);
      if (!name) throw new HttpError(400, "the team needs a name");
      sql.run("UPDATE accounts_teams SET name = ? WHERE id = ?", name, a.team.id);
      return json({ team: toTeam({ ...a.team, name }, a.role) });
    },
    "GET /v1/teams/:id/members": (req, rc) => {
      const a = memberOf(rc, req.params.id!);
      const members = sql
        .all<MemberRow & { email: string | null; name: string | null }>(
          "SELECT m.*, u.email AS email, u.name AS name FROM accounts_members m JOIN accounts_users u ON u.id = m.user_id WHERE m.team_id = ? ORDER BY m.created_at, m.rowid",
          a.team.id,
        )
        .map((m): A.Member => ({ userId: m.user_id, email: m.email, name: m.name, role: m.role, joinedAt: m.created_at }));
      const invites = sql
        .all<{ email: string; role: A.Role; invited_by: string; created_at: number }>("SELECT * FROM accounts_invites WHERE team_id = ? ORDER BY created_at", a.team.id)
        .map((i): A.Invite => ({ email: i.email, role: i.role, invitedBy: i.invited_by, createdAt: i.created_at }));
      return json({ members, invites });
    },
    "POST /v1/teams/:id/members": async (req, rc) => {
      const a = memberOf(rc, req.params.id!, true);
      const b = await body<A.AddMemberRequest>(req);
      const role = b.role ?? "member";
      if (!isRole(role)) throw new HttpError(400, "role is admin or member");
      const email = normEmail(b.email);
      // By email, only an account whose email the identity provider verified: anyone can sign up with any address.
      const target = b.userId ? userById(String(b.userId)) : email ? sql.get<UserRow>("SELECT * FROM accounts_users WHERE email = ? AND email_verified = 1", email) : undefined;
      if (target) {
        addMember(a.team.id, target.id, role);
        const m = membership(a.team.id, target.id)!;
        return json({ member: { userId: target.id, email: target.email, name: target.name, role: m.role, joinedAt: m.created_at } } satisfies A.AddMemberResponse);
      }
      if (b.userId || !email) throw new HttpError(404, "no such user");
      sql.run("INSERT OR REPLACE INTO accounts_invites (team_id, email, role, invited_by, created_at) VALUES (?, ?, ?, ?, ?)", a.team.id, email, role, a.user.id, now());
      return json({ invite: { email, role, invitedBy: a.user.id, createdAt: now() } } satisfies A.AddMemberResponse);
    },
    "DELETE /v1/teams/:id/invites/:email": (req, rc) => {
      const a = memberOf(rc, req.params.id!, true);
      sql.run("DELETE FROM accounts_invites WHERE team_id = ? AND email = ?", a.team.id, normEmail(req.params.email));
      return json({ ok: true });
    },
    "POST /v1/teams/:id/members/:userId": async (req, rc) => {
      const a = memberOf(rc, req.params.id!, true);
      const role = (await body<A.SetRoleRequest>(req)).role;
      if (!isRole(role)) throw new HttpError(400, "role is admin or member");
      const m = membership(a.team.id, req.params.userId!);
      if (!m) throw new HttpError(404, "not a member");
      if (m.role === "admin" && role !== "admin" && admins(a.team.id) <= 1) throw new HttpError(400, "a team needs an admin");
      sql.run("UPDATE accounts_members SET role = ? WHERE team_id = ? AND user_id = ?", role, a.team.id, m.user_id);
      return json({ ok: true });
    },
    "DELETE /v1/teams/:id/members/:userId": (req, rc) => {
      const target = req.params.userId!;
      const a = memberOf(rc, req.params.id!);
      if (target !== a.user.id && a.role !== "admin") throw new HttpError(403, "team admins only");
      const m = membership(a.team.id, target);
      if (!m) throw new HttpError(404, "not a member");
      if (m.role === "admin" && admins(a.team.id) <= 1) throw new HttpError(400, "a team needs an admin");
      sql.transaction(() => {
        sql.run("DELETE FROM accounts_members WHERE team_id = ? AND user_id = ?", a.team.id, target);
        sql.run("UPDATE accounts_tokens SET revoked_at = ? WHERE team_id = ? AND user_id = ? AND revoked_at IS NULL", now(), a.team.id, target);
      });
      endTerms(a.team.id, target);
      return json({ ok: true });
    },

    // ----- API tokens -----

    "GET /v1/tokens": (_req, rc) => {
      const a = account(rc);
      const rows = sql.all<TokenRow>(
        "SELECT * FROM accounts_tokens WHERE user_id = ? AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at > ?) ORDER BY created_at DESC",
        a.user.id,
        now(),
      );
      return json({ tokens: rows.filter((t) => a.via !== "token" || t.team_id === a.p.teamId).map(toToken) });
    },
    "POST /v1/tokens": async (req, rc) => {
      const a = person(rc);
      const b = await body<A.CreateTokenRequest>(req);
      const days = b.expiresInDays === null ? null : Number(b.expiresInDays ?? TOKEN_DAYS);
      if (days !== null && !(days > 0 && days <= 3650)) throw new HttpError(400, "expiresInDays is 1 to 3650, or null for no expiry");
      const { token, row } = mintToken(a.user.id, a.team.id, String(b.name ?? "API token").slice(0, 100), days);
      return json({ token, info: toToken(row) } satisfies A.CreateTokenResponse);
    },
    "DELETE /v1/tokens/:id": (req, rc) => {
      const a = account(rc);
      const t = sql.get<TokenRow>("SELECT * FROM accounts_tokens WHERE id = ? AND user_id = ?", req.params.id!, a.user.id);
      if (!t || (a.via === "token" && t.team_id !== a.p.teamId)) throw new HttpError(404, "not found");
      sql.run("UPDATE accounts_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL", now(), t.id);
      return json({ ok: true });
    },

    // ----- CLI sign-in (device code) -----

    "POST /v1/auth/device": {
      public: true,
      handler: async (req, rc) => {
        const b = await body<A.DeviceStartRequest>(req);
        sql.run("DELETE FROM accounts_device WHERE expires_at < ?", now() - DEVICE_MS);
        const deviceCode = secret("dc_");
        const code = userCode();
        sql.run(
          "INSERT INTO accounts_device (device_hash, user_code, client_name, status, created_at, expires_at) VALUES (?, ?, ?, 'pending', ?, ?)",
          sha(deviceCode),
          code,
          typeof b.clientName === "string" ? b.clientName.slice(0, 80) : null,
          now(),
          now() + DEVICE_MS,
        );
        const base = (env.CLOUD_TS_PUBLIC_URL ?? rc.url.origin).replace(/\/$/, "");
        return json({
          deviceCode,
          userCode: code,
          verificationUrl: `${base}/v1/auth/device/verify?code=${code}`,
          intervalSec: DEVICE_INTERVAL_S,
          expiresInSec: DEVICE_MS / 1000,
        } satisfies A.DeviceStartResponse);
      },
    },
    "GET /v1/auth/device/:userCode": (req, rc) => {
      account(rc);
      return json({ device: toDevice(liveDevice(req.params.userCode!)) });
    },
    "POST /v1/auth/device/approve": async (req, rc) => {
      const a = person(rc);
      const b = await body<A.DeviceDecisionRequest>(req);
      const d = liveDevice(String(b.userCode ?? ""));
      if (d.status !== "pending") throw new HttpError(409, `this code was already ${d.status === "done" ? "used" : d.status}`);
      const team = b.teamId ? teamByAnyId(String(b.teamId)) : a.team;
      if (!team || !membership(team.id, a.user.id)) throw new HttpError(404, "no such team");
      sql.run("UPDATE accounts_device SET status = 'approved', user_id = ?, team_id = ? WHERE device_hash = ? AND status = 'pending'", a.user.id, team.id, d.device_hash);
      return json({ ok: true });
    },
    "POST /v1/auth/device/deny": async (req, rc) => {
      person(rc);
      const d = liveDevice(String((await body<A.DeviceDecisionRequest>(req)).userCode ?? ""));
      sql.run("UPDATE accounts_device SET status = 'denied' WHERE device_hash = ? AND status = 'pending'", d.device_hash);
      return json({ ok: true });
    },
    "POST /v1/auth/device/token": {
      public: true,
      handler: async (req) => {
        const b = await body<A.DevicePollRequest>(req);
        const fail = (error: A.DevicePollError) => json({ error }, 400);
        const d = sql.get<DeviceRow>("SELECT * FROM accounts_device WHERE device_hash = ?", sha(String(b.deviceCode ?? "")));
        if (!d || d.expires_at < now() || d.status === "done") return fail("expired_token");
        if (d.status === "pending") return fail("authorization_pending");
        const m = d.status === "approved" && d.user_id && d.team_id ? membership(d.team_id, d.user_id) : undefined;
        if (!m) return fail("access_denied");
        // No await between the read above and this write, so the code yields exactly one token.
        sql.run("UPDATE accounts_device SET status = 'done' WHERE device_hash = ?", d.device_hash);
        const { token } = mintToken(m.user_id, m.team_id, `CLI${d.client_name ? ` (${d.client_name})` : ""}`, TOKEN_DAYS);
        return json({ token, user: toUser(userById(m.user_id)!), team: toTeam(teamById(m.team_id)!, m.role) } satisfies A.DevicePollResponse);
      },
    },
    "GET /v1/auth/device/verify": { public: true, handler: () => verifyPage() },
  };

  const wrap =
    (h: RouteHandler): RouteHandler =>
    async (req: RouteRequest, rc: RequestCtx) => {
      try {
        return await h(req, rc);
      } catch (e) {
        if (e instanceof HttpError) return json({ error: e.message }, e.status);
        throw e;
      }
    };

  return {
    name: "accounts",
    // Bun only: users, sessions and token -> team are global data; on the edge that lookup is the TeamResolver's.
    runtimes: ["bun"],
    init(ctx) {
      sql = ctx.sql;
      env = ctx.env;
      endTerms = (teamId, userId) => ctx.control.endTermsOf(teamId, userId);
      const providers = o.providers ?? providersFromEnv(env);
      verifier = providers.length ? new JwtVerifier(providers, o.fetch ?? fetch, now) : null;
      allowedOrigins = new Set((env.CLOUD_TS_ALLOWED_ORIGINS ?? "").split(",").map((s) => s.trim()).filter(Boolean));
      sql.exec(`
        CREATE TABLE IF NOT EXISTS accounts_users (id TEXT PRIMARY KEY, email TEXT, name TEXT, external_id TEXT UNIQUE,
          email_verified INTEGER NOT NULL DEFAULT 0, password_hash TEXT, created_at INTEGER NOT NULL);
        CREATE UNIQUE INDEX IF NOT EXISTS accounts_users_password_email ON accounts_users (email) WHERE password_hash IS NOT NULL;
        CREATE INDEX IF NOT EXISTS accounts_users_email ON accounts_users (email);
        CREATE TABLE IF NOT EXISTS accounts_teams (id TEXT PRIMARY KEY, name TEXT NOT NULL, external_id TEXT UNIQUE,
          personal_of TEXT UNIQUE, created_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS accounts_members (team_id TEXT NOT NULL, user_id TEXT NOT NULL, role TEXT NOT NULL,
          created_at INTEGER NOT NULL, PRIMARY KEY (team_id, user_id));
        CREATE INDEX IF NOT EXISTS accounts_members_user ON accounts_members (user_id);
        CREATE TABLE IF NOT EXISTS accounts_invites (team_id TEXT NOT NULL, email TEXT NOT NULL, role TEXT NOT NULL,
          invited_by TEXT NOT NULL, created_at INTEGER NOT NULL, PRIMARY KEY (team_id, email)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS accounts_sessions (hash TEXT PRIMARY KEY, id TEXT NOT NULL UNIQUE, user_id TEXT NOT NULL,
          team_id TEXT NOT NULL, created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL, last_seen_at INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS accounts_tokens (id TEXT PRIMARY KEY, hash TEXT NOT NULL UNIQUE, user_id TEXT NOT NULL,
          team_id TEXT NOT NULL, name TEXT NOT NULL, hint TEXT NOT NULL, created_at INTEGER NOT NULL, last_used_at INTEGER,
          expires_at INTEGER, revoked_at INTEGER);
        CREATE TABLE IF NOT EXISTS accounts_device (device_hash TEXT PRIMARY KEY, user_code TEXT NOT NULL UNIQUE, client_name TEXT,
          status TEXT NOT NULL, user_id TEXT, team_id TEXT, created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL) WITHOUT ROWID;
      `);
    },
    authenticate: (req) => authenticate(req),
    routes: () => Object.fromEntries(Object.entries(routes).map(([k, v]) => [k, typeof v === "function" ? wrap(v) : { public: true as const, handler: wrap(v.handler) }])) as Routes,
  };
}

/**
 * The page a person opens to approve a CLI sign-in. Self-contained (the web app can replace
 * it with its own view on the same routes). Nothing from the request is written into the
 * markup; the script reads the code from the URL and only ever sets textContent.
 */
function verifyPage(): Response {
  const nonce = randomBytes(16).toString("base64");
  const html = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Sign in to the CLI</title>
<style nonce="${nonce}">body{font:15px system-ui;max-width:26rem;margin:4rem auto;padding:0 1rem}code{font-size:1.4rem;letter-spacing:.1em}
input,button{font:inherit;padding:.4rem .7rem;margin:.2rem .2rem .2rem 0}[hidden]{display:none}#msg{color:#a00}</style>
<h1>Sign in to the CLI</h1>
<form id="login" hidden><p>Sign in first.</p><input name="email" type="email" placeholder="Email" required>
<input name="password" type="password" placeholder="Password" required><button>Sign in</button></form>
<div id="ask" hidden><p>A command-line client<span id="client"></span> asks to act as <b id="who"></b> in <b id="team"></b>.</p>
<p>Check that it shows this code:</p><p><code id="code"></code></p>
<button id="yes">Approve</button><button id="no">Deny</button></div>
<p id="done" hidden></p><p id="msg"></p>
<script nonce="${nonce}">
const $ = (id) => document.getElementById(id), code = new URLSearchParams(location.search).get("code") || "";
const call = async (method, path, body) => { const r = await fetch(path, { method, headers: { "content-type": "application/json" }, body: body && JSON.stringify(body) }); return { ok: r.ok, status: r.status, j: await r.json().catch(() => ({})) }; };
const finish = (t) => { $("ask").hidden = true; $("done").hidden = false; $("done").textContent = t; };
async function load() {
  $("msg").textContent = "";
  const me = await call("GET", "/v1/auth/me");
  if (!me.ok) { $("login").hidden = false; return; }
  $("login").hidden = true;
  const d = await call("GET", "/v1/auth/device/" + encodeURIComponent(code));
  if (!d.ok) return finish(d.j.error || "No such code.");
  if (d.j.device.status !== "pending") return finish("This code was already used.");
  $("who").textContent = me.j.user.email || me.j.user.name || me.j.user.id; $("team").textContent = me.j.team.name;
  $("client").textContent = d.j.device.clientName ? " (" + d.j.device.clientName + ")" : ""; $("code").textContent = d.j.device.userCode;
  $("ask").hidden = false;
}
$("login").onsubmit = async (e) => { e.preventDefault(); const f = new FormData(e.target);
  const r = await call("POST", "/v1/auth/login", { email: f.get("email"), password: f.get("password") });
  if (r.ok) load(); else $("msg").textContent = r.j.error || "Sign-in failed."; };
const decide = (what, said) => async () => { const r = await call("POST", "/v1/auth/device/" + what, { userCode: code });
  if (r.ok) finish(said); else $("msg").textContent = r.j.error || "That did not work."; };
$("yes").onclick = decide("approve", "Approved. You can go back to the terminal.");
$("no").onclick = decide("deny", "Denied.");
load();
</script>`;
  return new Response(html, {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store",
      "x-frame-options": "DENY", // the Approve button must not be framed by another site
      "content-security-policy": `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; connect-src 'self'; frame-ancestors 'none'; form-action 'none'`,
    },
  });
}

// The registered feature keeps one instance per control plane, so two in one process (tests) never share state.
const instances = new WeakMap<FeatureCtx, Feature>();
function forCtx(ctx: FeatureCtx): Feature {
  let f = instances.get(ctx);
  if (!f) instances.set(ctx, (f = createAccounts()));
  return f;
}
export const accounts: Feature = {
  name: "accounts",
  // Bun only: users, sessions and token -> team are global data; on the edge that lookup is the TeamResolver's.
  runtimes: ["bun"],
  init: (ctx) => forCtx(ctx).init!(ctx),
  authenticate: (req, ctx) => forCtx(ctx).authenticate!(req, ctx),
  routes: (ctx) => forCtx(ctx).routes!(ctx),
};
