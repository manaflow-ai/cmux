// The cmux sign-in in front of the page. It is the only thing that says who may use it.
//
// cmux's sign-in service emails a code to the one address that is named here, and the person types it
// into the page. The caller never chooses the address. A sign-in link would be easier, but it is not
// safe here: anyone who can open this page could ask for a link, send it to the owner, and be let in
// when the owner confirms it. A code helps only the browser that asked for it, and only the owner
// can read it (cmux-stack-auth/src/browser_sign_in.rs does the same).
//
// Only the account is wanted from cmux, so its session is ended at once and no cmux token is kept.
// The browser gets a session of this page's own:
//
//  - a random value in a cookie that no script can read, held here only as a hash;
//  - good for one device. Cookies do not keep to one port, so another server on this machine could
//    see this one, but it is of no use from any other device;
//  - over after a week, or at once on Sign Out.
import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { readFileSync, renameSync, writeFileSync } from "node:fs";

const CONFIG = "https://cmux.com/api/cli/config";
// Where the link in that email goes. It signs the owner in to cmux.com only, never to this page.
const CALLBACK = "https://cmux.com/handler/magic-link-callback";
const KEEP_MS = 7 * 24 * 3600_000;
const LOGIN_MS = 15 * 60_000;
/** Emails in LOGIN_MS: for one device, and for all. One device cannot use up the owner's. */
const MOST_EACH = 3;
const MOST = 12;
/** Codes one browser may try for one email. */
const TRIES = 5;
const COOKIE = "__Host-cmux-web";
const PENDING = "__Host-cmux-web-pending";

const hash = (text) => createHash("sha256").update(text).digest("hex");
const same = (a, b) => timingSafeEqual(Buffer.from(hash(a)), Buffer.from(hash(b)));
// Lax, so that a link to the page from elsewhere still finds the session; the bridge checks the origin
// of every socket and every POST itself.
const set = (name, value, seconds) =>
  `${name}=${value}; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=${Math.floor(seconds)}`;

/** cmux's public ID for an account (`cmux whoami`), as its backend derives it. */
export const cmuxUser = (project, id) => `user_${hash(`stack:${project}:${id}`).slice(0, 20)}`;

/** Every value a request has for a cookie: a server on another port may have set one of the same name. */
export function cookies(header, name) {
  return (header ?? "")
    .split(";")
    .map((part) => part.trim().split("="))
    .filter(([key, value]) => key === name && /^[\w-]{43}$/.test(value ?? ""))
    .map(([, value]) => value)
    .slice(0, 4);
}

export class SignIn {
  #pending = new Map();
  #sessions = new Map();
  #emails = [];
  constructor({ account, email, file, call = fetch, now = Date.now, config = CONFIG }) {
    Object.assign(this, { account, email, file, call, now, config });
    try {
      for (const [id, session] of JSON.parse(readFileSync(file, "utf8")))
        if (session.account === account) this.#sessions.set(id, session);
    } catch (error) {
      // An unreadable file means that everyone signs in again.
      if (error.code !== "ENOENT") console.error("mac-bridge: sign-in file", error.message);
    }
  }
  #save() {
    writeFileSync(`${this.file}.new`, JSON.stringify([...this.#sessions]), { mode: 0o600 });
    renameSync(`${this.file}.new`, this.file);
  }
  async #ask(url, { method = "POST", headers, body } = {}) {
    const response = await this.call(url, {
      method,
      headers,
      redirect: "error",
      signal: AbortSignal.timeout(15_000),
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
    return { ok: response.ok, status: response.status, data: await response.json().catch(() => null) };
  }

  /** The ID of the session this request carries, on the device it was made for, or null. */
  find(header, device) {
    for (const value of cookies(header, COOKIE)) {
      const id = hash(value);
      if (this.alive(id) && this.#sessions.get(id).device === device) return id;
    }
    return null;
  }
  alive(id) {
    const session = this.#sessions.get(id);
    if (session && session.until > this.now()) return true;
    this.#sessions.delete(id);
    return false;
  }

  /** Emails the owner a code. The cookie ties the code to the browser that asked. */
  async start(device) {
    const now = this.now();
    for (const [id, one] of this.#pending) if (one.until < now) this.#pending.delete(id);
    this.#emails = this.#emails.filter(({ at }) => at > now - LOGIN_MS);
    if (this.#emails.length >= MOST || this.#emails.filter((one) => one.device === device).length >= MOST_EACH)
      return { state: "busy" };
    this.#emails.push({ device, at: now }); // It counts from now, before cmux answers.
    try {
      const { data } = await this.#ask(this.config, { method: "GET" });
      const { apiUrl: api, projectId: project, publishableClientKey } = data.auth;
      if (new URL(api).protocol !== "https:") throw new Error("not https");
      const headers = {
        "content-type": "application/json",
        "x-stack-access-type": "client",
        "x-stack-project-id": project,
        "x-stack-publishable-client-key": publishableClientKey,
      };
      const emailed = await this.#ask(`${api}/auth/otp/send-sign-in-code`, {
        headers,
        body: { email: this.email, callback_url: CALLBACK },
      });
      if (!emailed.ok) throw new Error(`answer ${emailed.status}`);
      const { nonce } = emailed.data;
      if (typeof nonce !== "string" || !nonce) throw new Error("no nonce");
      const value = randomBytes(32).toString("base64url");
      this.#pending.set(hash(value), { device, until: now + LOGIN_MS, api, project, headers, nonce, tries: TRIES });
      return { state: "code", cookie: set(PENDING, value, LOGIN_MS / 1000) };
    } catch (error) {
      console.error("mac-bridge: sign-in start", error.message);
      return { state: "failed" };
    }
  }

  #waiting(header, device) {
    for (const id of cookies(header, PENDING).map(hash)) {
      const one = this.#pending.get(id);
      if (one?.device === device && one.until > this.now()) return { id, one };
    }
    return null;
  }
  /** Whether this browser has a code to type: a phone may load the page again after its mail app. */
  waiting(header, device) {
    return this.#waiting(header, device) !== null;
  }

  /** Tries the code: "done" with the session's cookie, "wrong", "ended", or "failed" when cmux did not answer. */
  async finish(header, device, code) {
    const found = this.#waiting(header, device);
    if (!found) return { state: "ended" };
    const { id, one } = found;
    const typed = String(code ?? "").replace(/[\s-]/g, "");
    if (!/^[a-z0-9]{4,12}$/i.test(typed)) return { state: "wrong" };
    if (one.asking) return { state: "failed" };
    one.asking = true;
    try {
      // Counted before the answer, so that no failure gives a free guess.
      if (--one.tries <= 0) this.#pending.delete(id);
      const { ok, status, data } = await this.#ask(`${one.api}/auth/otp/sign-in`, {
        headers: one.headers,
        body: { code: typed.toLowerCase() + one.nonce },
      });
      if (!ok && (status === 408 || status === 429 || status >= 500)) return { state: "failed" };
      if (!ok) return { state: this.#pending.has(id) ? "wrong" : "ended" };
      this.#pending.delete(id); // The code is spent, whatever comes next.
      if (typeof data?.refresh_token !== "string") return { state: "ended" };
      const user = await this.#who(one, data.refresh_token);
      if (!user || !same(user, this.account)) {
        console.error("mac-bridge: the emailed code signed in to another account than --account");
        return { state: "ended" };
      }
      const value = randomBytes(32).toString("base64url");
      const until = this.now() + KEEP_MS;
      for (const old of [...this.#sessions.keys()]) this.alive(old);
      this.#sessions.set(hash(value), { device, until, account: this.account });
      this.#save();
      return { state: "done", cookie: set(COOKIE, value, KEEP_MS / 1000) };
    } catch (error) {
      console.error("mac-bridge: sign-in", error.message);
      return { state: this.#pending.has(id) ? "failed" : "ended" };
    } finally {
      one.asking = false;
    }
  }
  /** The account the code belongs to, from cmux itself. Its session ends here. */
  async #who({ api, headers, project }, refresh) {
    const session = await this.#ask(`${api}/auth/sessions/current/refresh`, {
      headers: { ...headers, "x-stack-refresh-token": refresh },
      body: {},
    });
    const access = session.data?.access_token;
    if (!session.ok || typeof access !== "string") return null;
    const own = { ...headers, "x-stack-access-token": access, "x-stack-refresh-token": refresh };
    try {
      const { ok, data } = await this.#ask(`${api}/users/me`, { method: "GET", headers: own });
      if (!ok || typeof data?.id !== "string" || !data.id || data.is_anonymous || data.is_restricted) return null;
      return cmuxUser(project, data.id);
    } finally {
      const ended = await this.#ask(`${api}/auth/sessions/current`, { method: "DELETE", headers: own }).catch(
        () => null,
      );
      if (!ended?.ok) console.error("mac-bridge: the cmux session of a sign-in was not ended", ended?.status ?? "");
    }
  }

  /** Ends the request's session. Answers its ID and the cookie that clears the browser's. */
  end(header, device) {
    const id = this.find(header, device);
    if (id) {
      this.#sessions.delete(id);
      this.#save();
    }
    return { id, cookie: set(COOKIE, "", 0) };
  }
}
