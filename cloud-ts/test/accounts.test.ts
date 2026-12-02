import { afterAll, beforeAll, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { FromControl, MachineInfo, Principal, ThreadInfo, ToControl } from "@cloud-ts/protocol";
import { deviceSignIn, SignInError } from "../packages/client/src/auth.ts";
import type * as A from "@cloud-ts/protocol/ext/auth";
import { start } from "../server/control/src/main.ts";

const ISSUER = "https://idp.test/projects/p1";
const AUDIENCE = "p1";
const OPERATOR = "operator-token";

let app: Awaited<ReturnType<typeof start>>;
let jwks: ReturnType<typeof Bun.serve>;
let idpKey: CryptoKeyPair;
let otherKey: CryptoKeyPair;
let jwksFetches = 0;

const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");

async function jwt(claims: Record<string, unknown>, o: { key?: CryptoKey; kid?: string; alg?: string } = {}) {
  const head = b64(JSON.stringify({ alg: o.alg ?? "ES256", typ: "JWT", kid: o.kid ?? "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: AUDIENCE, exp: Math.floor(Date.now() / 1000) + 600, ...claims }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, o.key ?? idpKey.privateKey, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${b64(sig)}`;
}

beforeAll(async () => {
  idpKey = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  otherKey = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", idpKey.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({
    port: 0,
    fetch: () => {
      jwksFetches++;
      return Response.json({ keys: [pub] });
    },
  });
  app = await start({
    port: 0,
    dataDir: mkdtempSync(join(tmpdir(), "cloud-ts-accounts-")),
    pool: { sm: 1 },
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: OPERATOR,
    env: {
      CLOUD_TS_JWT_ISSUER: ISSUER,
      CLOUD_TS_JWT_AUDIENCE: AUDIENCE,
      CLOUD_TS_JWT_JWKS_URL: `http://127.0.0.1:${jwks.port}/jwks.json`,
      CLOUD_TS_JWT_TEAM_CLAIM: "team",
      CLOUD_TS_SIGNUP: "open",
    },
  });
});
afterAll(() => {
  app.stop();
  jwks.stop(true);
});

type Cred = { cookie?: string; token?: string; team?: string; origin?: string };
async function api<T = Record<string, never>>(method: string, path: string, cred: Cred = {}, body?: unknown) {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (cred.cookie) headers.cookie = cred.cookie;
  if (cred.token) headers.authorization = `Bearer ${cred.token}`;
  if (cred.team) headers["x-cmux-team"] = cred.team;
  if (cred.origin) headers.origin = cred.origin;
  const r = await fetch(`${app.url}${path}`, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
  const j = (await r.json().catch(() => ({}))) as T & { error?: string };
  return { status: r.status, j, setCookie: r.headers.get("set-cookie") };
}

let n = 0;
async function signup(name: string) {
  const email = `${name}-${++n}@example.com`;
  const r = await api<A.SessionResponse>("POST", "/v1/auth/signup", {}, { email, password: "correct horse", name });
  expect(r.status).toBe(200);
  const cookie = r.setCookie!.split(";")[0]!;
  return { email, cookie, user: r.j.user, team: r.j.team, cred: { cookie } as Cred };
}

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(2);
  }
}

async function startThread(cred: Cred, body: object = {}): Promise<ThreadInfo> {
  const r = await api<{ thread: ThreadInfo }>("POST", "/v1/threads", cred, { agent: "echo", prompt: "Reply with exactly: ok", ...body });
  expect(r.status).toBe(200);
  return until(() => {
    const t = app.control.getThread(r.j.thread.id)!;
    return (t.marks.turn_end !== undefined || t.status === "error") && t;
  });
}

/** A live socket that records what it receives. */
async function live(o: { cred?: Cred; query?: string; protocols?: string[] } = {}) {
  const headers: Record<string, string> = {};
  if (o.cred?.cookie) headers.cookie = o.cred.cookie;
  if (o.cred?.token) headers.authorization = `Bearer ${o.cred.token}`;
  if (o.cred?.origin) headers.origin = o.cred.origin;
  const ws = new WebSocket(`${app.url.replace("http", "ws")}/v1/live${o.query ?? ""}`, { headers, protocols: o.protocols } as never);
  const got: FromControl[] = [];
  ws.onmessage = (e) => got.push(JSON.parse(String(e.data)) as FromControl);
  const open = await new Promise<boolean>((res) => {
    ws.onopen = () => res(true);
    ws.onerror = () => res(false);
    ws.onclose = () => res(false);
  });
  return { ws, got, open, send: (m: ToControl) => ws.send(JSON.stringify(m)) };
}

// ---------- sessions ----------

test("sign-up opens a cookie session; log-in, log-out and a wrong password behave", async () => {
  const a = await signup("ann");
  expect(a.team.personal).toBe(true);
  expect(a.team.role).toBe("admin");

  const me = await api<A.Me>("GET", "/v1/auth/me", a.cred);
  expect(me.j.user.email).toBe(a.email);
  expect(me.j.via).toBe("session");
  const core = await api<{ principal: Principal }>("GET", "/v1/me", a.cred);
  expect(core.j.principal).toMatchObject({ kind: "user", userId: a.user.id, teamId: a.team.id, role: "admin" });
  expect(core.j.principal.sessionId).toBeTruthy();

  expect((await api("POST", "/v1/auth/login", {}, { email: a.email, password: "nope nope" })).status).toBe(401);
  expect((await api("POST", "/v1/auth/login", {}, { email: "nobody@example.com", password: "correct horse" })).status).toBe(401);
  expect((await api("POST", "/v1/auth/signup", {}, { email: a.email, password: "another one" })).status).toBe(409);
  expect((await api("POST", "/v1/auth/signup", {}, { email: "x@example.com", password: "short" })).status).toBe(400);

  const again = await api("POST", "/v1/auth/login", {}, { email: a.email.toUpperCase(), password: "correct horse" });
  expect(again.status).toBe(200);
  expect(again.setCookie).toContain("HttpOnly");
  expect(again.setCookie).toContain("SameSite=Lax");
  const second = { cookie: again.setCookie!.split(";")[0]! };
  expect((await api("POST", "/v1/auth/logout", second)).status).toBe(200);
  expect((await api("GET", "/v1/auth/me", second)).status).toBe(401);
  expect((await api("GET", "/v1/auth/me", a.cred)).status).toBe(200); // the other session lives on
});

test("no credential is 401; the operator token is the local principal; secrets are hashed at rest", async () => {
  expect((await api("GET", "/v1/threads")).status).toBe(401);
  expect((await api("GET", "/v1/threads", { cookie: "cloud_ts_session=cs_made-up" })).status).toBe(401);
  const op = await api<{ principal: Principal }>("GET", "/v1/me", { token: OPERATOR });
  expect(op.j.principal.teamId).toBe("local");

  const a = await signup("hash");
  const value = a.cookie.split("=")[1]!;
  const rows = app.sql.all<{ hash: string }>("SELECT hash FROM accounts_sessions");
  expect(rows.some((r) => r.hash === value)).toBe(false);
  expect(rows.some((r) => r.hash === createHash("sha256").update(value).digest("hex"))).toBe(true);
  const u = app.sql.get<{ password_hash: string }>("SELECT password_hash FROM accounts_users WHERE id = ?", a.user.id)!;
  expect(u.password_hash).toStartWith("pbkdf2-sha256$");
  expect(u.password_hash).not.toContain("correct horse");
});

test("the session cookie does not count for another site's requests", async () => {
  const a = await signup("csrf");
  expect((await api("POST", "/v1/tokens", { ...a.cred, origin: "https://evil.example" }, {})).status).toBe(401);
  expect((await api("POST", "/v1/tokens", { ...a.cred, origin: app.url }, {})).status).toBe(200);
  expect((await live({ cred: { ...a.cred, origin: "https://evil.example" } })).open).toBe(false);
  const ok = await live({ cred: { ...a.cred, origin: app.url } });
  expect(ok.open).toBe(true);
  ok.ws.close();
});

// ---------- API tokens ----------

test("API tokens: create, use, list without the secret, revoke; stored as a hash", async () => {
  const a = await signup("tok");
  const made = await api<A.CreateTokenResponse>("POST", "/v1/tokens", a.cred, { name: "ci" });
  expect(made.status).toBe(200);
  const token = made.j.token;
  expect(token).toStartWith("cmux_pat_");

  const stored = app.sql.all<Record<string, unknown>>("SELECT * FROM accounts_tokens WHERE id = ?", made.j.info.id);
  expect(JSON.stringify(stored)).not.toContain(token);
  expect(stored[0]!.hash).toBe(createHash("sha256").update(token).digest("hex"));

  const me = await api<A.Me>("GET", "/v1/auth/me", { token });
  expect(me.j).toMatchObject({ via: "token", user: { id: a.user.id }, team: { id: a.team.id } });
  const viaQuery = await fetch(`${app.url}/v1/me?token=${token}`).then((r) => r.json() as Promise<{ principal: Principal }>);
  expect(viaQuery.principal.userId).toBe(a.user.id);

  const list = await api<{ tokens: A.ApiToken[] }>("GET", "/v1/tokens", a.cred);
  expect(list.j.tokens.map((t) => t.name)).toEqual(["ci"]);
  expect(JSON.stringify(list.j)).not.toContain(token);
  expect(list.j.tokens[0]!.lastUsedAt).toBeGreaterThan(0);

  // A token cannot mint more credentials, and acts only in its own team.
  expect((await api("POST", "/v1/tokens", { token }, {})).status).toBe(403);
  const b = await signup("tok-other");
  expect((await api("GET", "/v1/me", { token, team: b.team.id })).status).toBe(401);
  expect((await api("DELETE", `/v1/tokens/${made.j.info.id}`, b.cred)).status).toBe(404);

  expect((await api("GET", "/v1/me", { token: `${token}x` })).status).toBe(401);
  expect((await api("DELETE", `/v1/tokens/${made.j.info.id}`, a.cred)).status).toBe(200);
  expect((await api("GET", "/v1/me", { token })).status).toBe(401);
  expect((await api<{ tokens: A.ApiToken[] }>("GET", "/v1/tokens", a.cred)).j.tokens).toEqual([]);

  const expired = await api<A.CreateTokenResponse>("POST", "/v1/tokens", a.cred, { expiresInDays: 1 });
  app.sql.run("UPDATE accounts_tokens SET expires_at = ? WHERE id = ?", Date.now() - 1, expired.j.info.id);
  expect((await api("GET", "/v1/me", { token: expired.j.token })).status).toBe(401);
});

// ---------- CLI device sign-in ----------

test("CLI sign-in: code, approval in the browser, poll returns a token exactly once", async () => {
  const a = await signup("cli");
  const d = (await api<A.DeviceStartResponse>("POST", "/v1/auth/device", {}, { clientName: "laptop" })).j;
  expect(d.userCode).toMatch(/^[A-Z]{4}-[A-Z]{4}$/);
  expect(d.verificationUrl).toBe(`${app.url}/v1/auth/device/verify?code=${d.userCode}`);
  expect(JSON.stringify(app.sql.all("SELECT * FROM accounts_device"))).not.toContain(d.deviceCode);

  const poll = () => api<A.DevicePollResponse>("POST", "/v1/auth/device/token", {}, { deviceCode: d.deviceCode });
  expect((await poll()).j.error).toBe("authorization_pending");

  // Approval needs a signed-in person: not anonymous, not an API token.
  expect((await api("POST", "/v1/auth/device/approve", {}, { userCode: d.userCode })).status).toBe(401);
  const pat = (await api<A.CreateTokenResponse>("POST", "/v1/tokens", a.cred, {})).j.token;
  expect((await api("POST", "/v1/auth/device/approve", { token: pat }, { userCode: d.userCode })).status).toBe(403);
  expect((await poll()).j.error).toBe("authorization_pending");

  const info = await api<{ device: A.DeviceInfo }>("GET", `/v1/auth/device/${d.userCode.toLowerCase().replace("-", "")}`, a.cred);
  expect(info.j.device).toMatchObject({ clientName: "laptop", status: "pending" });
  expect((await api("POST", "/v1/auth/device/approve", a.cred, { userCode: d.userCode })).status).toBe(200);
  expect((await api("POST", "/v1/auth/device/approve", a.cred, { userCode: d.userCode })).status).toBe(409);

  const done = await poll();
  expect(done.status).toBe(200);
  expect(done.j.user.id).toBe(a.user.id);
  expect(done.j.team.id).toBe(a.team.id);
  const me = await api<{ principal: Principal }>("GET", "/v1/me", { token: done.j.token });
  expect(me.j.principal).toMatchObject({ userId: a.user.id, teamId: a.team.id });
  expect((await poll()).j.error).toBe("expired_token");
  expect((await api("POST", "/v1/auth/device/token", {}, { deviceCode: "dc_guess" })).j.error).toBe("expired_token");
});

test("CLI sign-in through the client helper; a denial and an expired code end the poll", async () => {
  const a = await signup("cli2");
  const res = await deviceSignIn({
    baseUrl: app.url,
    clientName: "helper",
    intervalMs: 5,
    onCode: (c) => void api("POST", "/v1/auth/device/approve", a.cred, { userCode: c.userCode }),
  });
  expect(res.user.id).toBe(a.user.id);
  const tokens = (await api<{ tokens: A.ApiToken[] }>("GET", "/v1/tokens", a.cred)).j.tokens;
  expect(tokens.map((t) => t.name)).toEqual(["CLI (helper)"]);

  const denied = deviceSignIn({ baseUrl: app.url, intervalMs: 5, onCode: (c) => void api("POST", "/v1/auth/device/deny", a.cred, { userCode: c.userCode }) });
  expect(await denied.catch((e: SignInError) => e.code)).toBe("access_denied");

  const d = (await api<A.DeviceStartResponse>("POST", "/v1/auth/device", {}, {})).j;
  app.sql.run("UPDATE accounts_device SET expires_at = ? WHERE user_code = ?", Date.now() - 1, d.userCode);
  expect((await api("POST", "/v1/auth/device/approve", a.cred, { userCode: d.userCode })).status).toBe(404);
  expect((await api("POST", "/v1/auth/device/token", {}, { deviceCode: d.deviceCode })).j.error).toBe("expired_token");
});

test("the approval page is served with framing and inline script locked down", async () => {
  const r = await fetch(`${app.url}/v1/auth/device/verify?code=%3Cscript%3Ealert(1)%3C/script%3E`);
  expect(r.status).toBe(200);
  expect(r.headers.get("x-frame-options")).toBe("DENY");
  expect(r.headers.get("content-security-policy")).toContain("frame-ancestors 'none'");
  expect(await r.text()).not.toContain("alert(1)");
});

// ---------- an outside identity provider's JWT ----------

test("a JWT from the configured identity provider signs a person in, with a personal team", async () => {
  const before = jwksFetches;
  const token = await jwt({ sub: "ext-user-1", email: "Ext1@Example.com", email_verified: true, name: "Ext One" });
  const me = await api<A.Me>("GET", "/v1/auth/me", { token });
  expect(me.status).toBe(200);
  expect(me.j).toMatchObject({ via: "jwt", user: { email: "ext1@example.com", emailVerified: true, name: "Ext One" }, team: { personal: true, role: "admin" } });

  // The same subject maps to the same user and team; the JWKS is fetched once, not per request.
  const again = await api<A.Me>("GET", "/v1/auth/me", { token: await jwt({ sub: "ext-user-1", email: "ext1@example.com", email_verified: true, name: "Ext One" }) });
  expect(again.j.user.id).toBe(me.j.user.id);
  expect(again.j.team.id).toBe(me.j.team.id);
  expect(jwksFetches - before).toBeLessThanOrEqual(1);

  // The token can be traded for a web session.
  const s = await api<A.SessionResponse>("POST", "/v1/auth/session", { token });
  expect(s.status).toBe(200);
  const viaCookie = await api<A.Me>("GET", "/v1/auth/me", { cookie: s.setCookie!.split(";")[0]! });
  expect(viaCookie.j).toMatchObject({ via: "session", user: { id: me.j.user.id } });
});

test("JWTs with a bad signature, issuer, audience, expiry, algorithm or an anonymous subject are refused", async () => {
  const bad: Record<string, string> = {
    "other key": await jwt({ sub: "u" }, { key: otherKey.privateKey }),
    "unknown kid": await jwt({ sub: "u" }, { kid: "k9" }),
    issuer: await jwt({ sub: "u", iss: "https://idp.test/projects/other" }),
    audience: await jwt({ sub: "u", aud: "someone-else" }),
    expired: await jwt({ sub: "u", exp: Math.floor(Date.now() / 1000) - 3600 }),
    "not yet valid": await jwt({ sub: "u", nbf: Math.floor(Date.now() / 1000) + 3600 }),
    "no subject": await jwt({}),
    anonymous: await jwt({ sub: "anon", is_anonymous: true }),
    "alg none": `${b64(JSON.stringify({ alg: "none", kid: "k1" }))}.${b64(JSON.stringify({ iss: ISSUER, aud: AUDIENCE, sub: "u", exp: 9999999999 }))}.AAAA`,
    "alg HS256": `${b64(JSON.stringify({ alg: "HS256", kid: "k1" }))}.${b64(JSON.stringify({ iss: ISSUER, aud: AUDIENCE, sub: "u", exp: 9999999999 }))}.AAAA`,
  };
  const good = await jwt({ sub: "u" });
  const [h, p, s] = good.split(".") as [string, string, string];
  bad["tampered payload"] = `${h}.${b64(JSON.stringify({ iss: ISSUER, aud: AUDIENCE, sub: "admin", exp: 9999999999 }))}.${s}`;
  for (const [what, token] of Object.entries(bad)) expect([what, (await api("GET", "/v1/me", { token })).status]).toEqual([what, 401]);
  expect((await api("GET", "/v1/me", { token: good })).status).toBe(200);
  expect(p).toBeTruthy();
});

test("the team comes from x-cmux-team and membership, or from a token minted for one team", async () => {
  const token = await jwt({ sub: "ext-user-2", email: "ext2@example.com", email_verified: true });
  const me = (await api<A.Me>("GET", "/v1/auth/me", { token })).j;
  const outsider = await signup("outsider");

  // Naming a team you are not in does not work, whatever the token says.
  expect((await api("GET", "/v1/me", { token, team: outsider.team.id })).status).toBe(401);
  expect((await api("GET", "/v1/me", { token: await jwt({ sub: "ext-user-2", role: "admin", team_id: outsider.team.id }), team: outsider.team.id })).status).toBe(401);

  // Once added, the header selects it and the role is the membership's.
  expect((await api("POST", `/v1/teams/${outsider.team.id}/members`, outsider.cred, { userId: me.user.id })).status).toBe(200);
  const p = await api<{ principal: Principal }>("GET", "/v1/me", { token, team: outsider.team.id });
  expect(p.j.principal).toMatchObject({ userId: me.user.id, teamId: outsider.team.id, role: "member" });

  // A team-bound token (the provider checked membership) acts in that team only.
  const bound = await jwt({ sub: "ext-user-2", team: "idp-team-7" });
  const bp = (await api<{ principal: Principal }>("GET", "/v1/me", { token: bound })).j.principal;
  expect(bp.role).toBe("member");
  expect(bp.teamId).not.toBe(me.team.id);
  expect((await api<{ principal: Principal }>("GET", "/v1/me", { token: bound, team: "idp-team-7" })).j.principal.teamId).toBe(bp.teamId);
  expect((await api("GET", "/v1/me", { token: bound, team: me.team.id })).status).toBe(401);
  // A claim naming one of our own team ids must not join that team.
  const sneaky = await api<{ principal: Principal }>("GET", "/v1/me", { token: await jwt({ sub: "ext-user-9", team: outsider.team.id }) });
  expect(sneaky.j.principal.teamId).not.toBe(outsider.team.id);
});

// ---------- teams ----------

test("teams: create, add and remove members, roles, and the last admin stays", async () => {
  const a = await signup("lead");
  const b = await signup("mate");
  const team = (await api<{ team: A.TeamWithRole }>("POST", "/v1/teams", a.cred, { name: "Rockets" })).j.team;
  expect(team).toMatchObject({ name: "Rockets", role: "admin", personal: false });
  const members = `/v1/teams/${team.id}/members`;

  // Outsiders cannot see or change it.
  expect((await api("GET", members, b.cred)).status).toBe(404);
  expect((await api("POST", members, b.cred, { userId: b.user.id, role: "admin" })).status).toBe(404);
  expect((await api("GET", "/v1/me", { ...b.cred, team: team.id })).status).toBe(401);

  expect((await api("POST", members, a.cred, { userId: b.user.id })).status).toBe(200);
  expect((await api<{ teams: A.TeamWithRole[] }>("GET", "/v1/teams", b.cred)).j.teams.map((t) => [t.name, t.role])).toEqual([
    ["Personal", "admin"],
    ["Rockets", "member"],
  ]);

  // A member reads the list but cannot manage it.
  expect((await api<{ members: A.Member[] }>("GET", members, b.cred)).j.members.map((m) => m.role)).toEqual(["admin", "member"]);
  const c = await signup("third");
  expect((await api("POST", members, b.cred, { userId: c.user.id })).status).toBe(403);
  expect((await api("POST", `${members}/${b.user.id}`, b.cred, { role: "admin" })).status).toBe(403);
  expect((await api("DELETE", `${members}/${a.user.id}`, b.cred)).status).toBe(403);
  expect((await api("POST", `/v1/teams/${team.id}`, b.cred, { name: "Mine" })).status).toBe(403);

  // The session can switch to the team; requests then act there.
  expect((await api("POST", "/v1/auth/team", b.cred, { teamId: team.id })).status).toBe(200);
  expect((await api<{ principal: Principal }>("GET", "/v1/me", b.cred)).j.principal).toMatchObject({ teamId: team.id, role: "member" });
  const bToken = (await api<A.CreateTokenResponse>("POST", "/v1/tokens", b.cred, {})).j.token;
  expect((await api<{ principal: Principal }>("GET", "/v1/me", { token: bToken })).j.principal.teamId).toBe(team.id);

  // The only admin can neither leave nor step down; with a second admin they can.
  expect((await api("DELETE", `${members}/${a.user.id}`, a.cred)).status).toBe(400);
  expect((await api("POST", `${members}/${a.user.id}`, a.cred, { role: "member" })).status).toBe(400);
  expect((await api("POST", `${members}/${b.user.id}`, a.cred, { role: "admin" })).status).toBe(200);
  expect((await api("POST", `${members}/${b.user.id}`, a.cred, { role: "member" })).status).toBe(200);

  // Removal ends access at once: the session falls back to the personal team, the team's token dies.
  expect((await api("DELETE", `${members}/${b.user.id}`, a.cred)).status).toBe(200);
  expect((await api<{ principal: Principal }>("GET", "/v1/me", b.cred)).j.principal.teamId).toBe(b.team.id);
  expect((await api("GET", "/v1/me", { token: bToken })).status).toBe(401);
  expect((await api("GET", members, b.cred)).status).toBe(404);
});

test("an invite by email is claimed only by an account whose email the provider verified", async () => {
  const a = await signup("inviter");
  const members = `/v1/teams/${a.team.id}/members`;
  const invited = await api<A.AddMemberResponse>("POST", members, a.cred, { email: "New.Hire@example.com", role: "member" });
  expect(invited.j.invite).toMatchObject({ email: "new.hire@example.com", role: "member" });

  // A password sign-up with that address proves nothing, and neither does an unverified claim.
  const squat = await api<A.SessionResponse>("POST", "/v1/auth/signup", {}, { email: "new.hire@example.com", password: "correct horse" });
  expect(squat.status).toBe(200);
  const unverified = await jwt({ sub: "hire-unverified", email: "new.hire@example.com", email_verified: "true" });
  expect((await api<A.Me>("GET", "/v1/auth/me", { token: unverified })).j.teams).toHaveLength(1);
  expect((await api<{ members: A.Member[] }>("GET", members, a.cred)).j.members).toHaveLength(1);

  const verified = await jwt({ sub: "hire", email: "new.hire@example.com", email_verified: true });
  const me = await api<A.Me>("GET", "/v1/auth/me", { token: verified });
  expect(me.j.teams.map((t) => t.id)).toContain(a.team.id);
  const after = (await api<{ members: A.Member[]; invites: A.Invite[] }>("GET", members, a.cred)).j;
  expect(after.members.map((m) => m.userId)).toContain(me.j.user.id);
  expect(after.invites).toEqual([]);
});

// ---------- ownership ----------

test("threads, machines and live subscriptions are scoped to the team", async () => {
  const a = await signup("owner");
  const b = await signup("stranger");
  await until(() => app.control.listMachines().find((m) => m.pooled && m.state === "ready"));

  // Pool spares belong to the operator: no team sees or drives one.
  const spare = app.control.listMachines().find((m) => m.pooled)!;
  expect((await api<{ machines: MachineInfo[] }>("GET", "/v1/machines", a.cred)).j.machines).toEqual([]);
  expect((await api("POST", `/v1/machines/${spare.id}/exec`, a.cred, { cmd: ["/bin/echo", "x"] })).status).toBe(404);
  expect((await api<{ machines: MachineInfo[] }>("GET", "/v1/machines", { token: OPERATOR })).j.machines.map((m) => m.id)).toContain(spare.id);

  const watcher = await live({ cred: b.cred }); // subscribed to everything before A does anything
  expect(watcher.open).toBe(true);
  watcher.send({ op: "sub", threadId: "*" });
  const own = await live({ cred: a.cred });
  own.send({ op: "sub", threadId: "*" });
  await Bun.sleep(20);

  const t = await startThread(a.cred);
  expect(t.status).not.toBe("error");
  expect(t.teamId).toBe(a.team.id);
  expect(t.createdBy).toBe(a.user.id);
  const m = app.control.getMachine(t.machineId!)!;
  expect(m.teamId).toBe(a.team.id);

  // The owner sees both.
  expect((await api<{ threads: ThreadInfo[] }>("GET", "/v1/threads", a.cred)).j.threads.map((x) => x.id)).toEqual([t.id]);
  expect((await api<{ machines: MachineInfo[] }>("GET", "/v1/machines", a.cred)).j.machines.map((x) => x.id)).toEqual([m.id]);
  expect((await api("GET", `/v1/threads/${t.id}/events`, a.cred)).status).toBe(200);

  // The stranger: every HTTP route answers as if they did not exist.
  expect((await api<{ threads: ThreadInfo[] }>("GET", "/v1/threads", b.cred)).j.threads).toEqual([]);
  expect((await api<{ machines: MachineInfo[] }>("GET", "/v1/machines", b.cred)).j.machines).toEqual([]);
  expect((await api("GET", `/v1/threads/${t.id}`, b.cred)).status).toBe(404);
  expect((await api("GET", `/v1/threads/${t.id}/events`, b.cred)).status).toBe(404);
  expect((await api("POST", `/v1/threads/${t.id}/prompt`, b.cred, { text: "hi" })).status).toBe(404);
  expect((await api("POST", `/v1/threads/${t.id}/cancel`, b.cred)).status).toBe(404);
  for (const action of ["pause", "resume", "delete", "snapshot", "exec"])
    expect((await api("POST", `/v1/machines/${m.id}/${action}`, b.cred, { cmd: ["/bin/echo", "x"] })).status).toBe(404);
  expect(app.control.getMachine(m.id)!.state).toBe("ready");

  // Nor can they start a thread on the owner's machine.
  const hijack = await startThread(b.cred, { machineId: m.id });
  expect(hijack.status).toBe("error");
  expect(hijack.machineId).toBeNull();

  // Live socket: no snapshot, no prompt, no cancel, no terminal, and nothing on the "*" feed.
  const seqBefore = app.control.getThread(t.id)!.lastSeq;
  watcher.send({ op: "sub", threadId: t.id });
  watcher.send({ op: "prompt", threadId: t.id, text: "from a stranger" });
  watcher.send({ op: "cancel", threadId: t.id });
  watcher.send({ op: "permission", threadId: t.id, requestId: "r", optionId: "allow" });
  watcher.send({ op: "term.open", machineId: m.id, termId: "stranger-term", cols: 80, rows: 24 });
  await until(() => watcher.got.filter((x) => x.op === "error").length >= 5);
  expect(app.control.getThread(t.id)!.lastSeq).toBe(seqBefore);
  expect(app.control.termOwner("stranger-term")).toBeUndefined();

  // The owner's own terminal cannot be driven or closed from the stranger's socket.
  own.send({ op: "term.open", machineId: m.id, termId: "owner-term", cols: 80, rows: 24 });
  await until(() => app.control.termOwner("owner-term"));
  watcher.send({ op: "term.input", termId: "owner-term", data: Buffer.from("echo stranger-$((1+1))\n").toString("base64") });
  watcher.send({ op: "term.close", termId: "owner-term" });
  watcher.send({ op: "term.open", machineId: m.id, termId: "owner-term", cols: 80, rows: 24 });
  own.send({ op: "term.input", termId: "owner-term", data: Buffer.from("echo owner-$((40+2))\n").toString("base64") });
  const termText = () =>
    own.got
      .filter((x) => x.op === "term.data")
      .map((x) => Buffer.from((x as { data: string }).data, "base64").toString())
      .join("");
  await until(() => termText().includes("owner-42"));
  expect(termText()).not.toContain("stranger-2");
  expect(app.control.termOwner("owner-term")).toBeDefined();

  // A second thread by the owner: the owner's feed hears of it, the stranger's hears nothing at all.
  const t2 = await startThread(a.cred);
  await until(() => own.got.some((x) => x.op === "thread" && x.thread.id === t2.id));
  expect(own.got.some((x) => x.op === "machine" && x.machine.id === t2.machineId)).toBe(true);
  // (All the stranger's feed ever carried is their own failed thread from above, and their own
  // team's activity nudges about it.)
  const ownNudge = (x: (typeof watcher.got)[number]) => x.op === "ext" && x.ns === "activity" && (x.body as { teamId?: string }).teamId === b.team.id;
  const leaked = watcher.got.filter((x) => x.op !== "error" && !(x.op === "thread" && x.thread.id === hijack.id) && !ownNudge(x));
  expect(leaked).toEqual([]);
  expect(JSON.stringify(watcher.got)).not.toContain(a.team.id);

  // A teammate, once added, sees the same records through the team header or a live socket.
  expect((await api("POST", `/v1/teams/${a.team.id}/members`, a.cred, { userId: b.user.id })).status).toBe(200);
  const asMate = { ...b.cred, team: a.team.id };
  expect((await api<{ threads: ThreadInfo[] }>("GET", "/v1/threads", asMate)).j.threads.map((x) => x.id).sort()).toEqual([t.id, t2.id].sort());
  expect((await api("GET", `/v1/threads/${t.id}`, asMate)).status).toBe(200);
  // Their personal team still holds only their own (failed) thread.
  expect((await api<{ threads: ThreadInfo[] }>("GET", "/v1/threads", b.cred)).j.threads.map((x) => x.id)).toEqual([hijack.id]);
  const mate = await live({ cred: b.cred, protocols: [`team.${a.team.id}`] });
  expect(mate.open).toBe(true);
  expect(mate.ws.protocol).toBe(`team.${a.team.id}`); // echoed, as browsers require
  mate.send({ op: "sub", threadId: t.id });
  await until(() => mate.got.some((x) => x.op === "snapshot" && x.threadId === t.id));

  for (const s of [watcher, own, mate]) s.ws.close();
});

test("a live ticket opens one socket, as the person and team that asked for it", async () => {
  const a = await signup("ticket");
  const t = await startThread(a.cred);
  const ticket = (await api<A.TicketResponse>("POST", "/v1/auth/ticket", a.cred)).j.ticket;
  const s = await live({ query: `?ticket=${ticket}` });
  expect(s.open).toBe(true);
  s.send({ op: "sub", threadId: t.id });
  await until(() => s.got.some((x) => x.op === "snapshot"));
  s.ws.close();
  expect((await live({ query: `?ticket=${ticket}` })).open).toBe(false); // single use
  expect((await live({ protocols: ["ticket.tk_made-up"] })).open).toBe(false);
  expect((await live()).open).toBe(false);

  const again = (await api<A.TicketResponse>("POST", "/v1/auth/ticket", a.cred)).j.ticket;
  const viaProto = await live({ protocols: [`ticket.${again}`] });
  expect(viaProto.open).toBe(true);
  viaProto.ws.close();
});

test("CLOUD_TS_AUTH_REQUIRED turns off the open local admin when no operator token is set", async () => {
  const opts = { port: 0, pool: {}, warmAgents: "", idlePauseMs: 0, development: false } as const;
  const open = await start({ ...opts, dataDir: mkdtempSync(join(tmpdir(), "cloud-ts-open-")), env: {} });
  const closed = await start({ ...opts, dataDir: mkdtempSync(join(tmpdir(), "cloud-ts-closed-")), env: { CLOUD_TS_AUTH_REQUIRED: "1" } });
  try {
    expect((await fetch(`${open.url}/v1/threads`)).status).toBe(200);
    expect((await fetch(`${closed.url}/v1/threads`)).status).toBe(401);
    expect((await fetch(`${closed.url}/v1/health`)).status).toBe(200);
    // Accounts still work there, and the two control planes in this process share nothing.
    const r = await fetch(`${closed.url}/v1/auth/signup`, { method: "POST", body: JSON.stringify({ email: "solo@example.com", password: "correct horse" }) });
    expect(r.status).toBe(200);
    const cookie = r.headers.get("set-cookie")!.split(";")[0]!;
    expect((await fetch(`${closed.url}/v1/threads`, { headers: { cookie } })).status).toBe(200);
    expect((await fetch(`${app.url}/v1/threads`, { headers: { cookie } })).status).toBe(401);
  } finally {
    open.stop();
    closed.stop();
  }
});
