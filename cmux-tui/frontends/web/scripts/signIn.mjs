// The cmux sign-in in front of the page. access.mjs has already let the device in; this asks who is
// holding it.
//
// It is the link sign-in `cmux login --device` uses: Stack gives a code, the person confirms it on
// cmux.com, and the answer says which account they are. Only that is wanted, so the cmux session is
// ended at once and no cmux token is kept. The browser gets a session of this page's own:
//
//  - a random value in a cookie that no script can read, held here only as a hash;
//  - good for one device. Cookies do not keep to one port, so another server on this machine could
//    see this one, but it is of no use from any other device;
//  - over after a week, or at once on Sign Out.
import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { readFileSync, renameSync, writeFileSync } from "node:fs";

const CONFIG = "https://cmux.com/api/cli/config";
const KEEP_MS = 7 * 24 * 3600_000;
const LOGIN_MS = 15 * 60_000;
const MOST = 20;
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
  constructor({ account, file, call = fetch, now = Date.now, config = CONFIG }) {
    Object.assign(this, { account, file, call, now, config });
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

  /** Asks cmux for a sign-in link. The cookie ties the answer to the browser that asked. */
  async start(device) {
    for (const [id, one] of this.#pending) if (one.until < this.now()) this.#pending.delete(id);
    if (this.#pending.size >= MOST) return { state: "busy" };
    const value = randomBytes(32).toString("base64url");
    const one = { device, until: this.now() + LOGIN_MS };
    this.#pending.set(hash(value), one); // It counts from now, before cmux answers.
    try {
      const { data } = await this.#ask(this.config, { method: "GET" });
      const { apiUrl, projectId, publishableClientKey, confirmUrl } = data.auth;
      one.project = projectId;
      one.api = apiUrl;
      one.headers = {
        "content-type": "application/json",
        "x-stack-access-type": "client",
        "x-stack-project-id": projectId,
        "x-stack-publishable-client-key": publishableClientKey,
      };
      const link = new URL(confirmUrl);
      if (link.protocol !== "https:" || new URL(apiUrl).protocol !== "https:") throw new Error("not https");
      const started = await this.#ask(`${apiUrl}/auth/cli`, {
        headers: one.headers,
        body: { expires_in_millis: LOGIN_MS },
      });
      if (!started.ok) throw new Error(`answer ${started.status}`);
      const { polling_code: code, login_code: login } = started.data;
      if (typeof code !== "string" || typeof login !== "string") throw new Error("no code");
      one.code = code;
      link.searchParams.set("login_code", login);
      return { state: "waiting", link: link.href, cookie: set(PENDING, value, LOGIN_MS / 1000) };
    } catch (error) {
      this.#pending.delete(hash(value));
      console.error("mac-bridge: sign-in start", error.message);
      return { state: "failed" };
    }
  }

  /** Where a sign-in is: "waiting", "done" with the session's cookie, "other" for another account, or "ended". */
  async poll(header, device) {
    const id = cookies(header, PENDING)
      .map(hash)
      .find((one) => this.#pending.get(one)?.device === device);
    const one = this.#pending.get(id);
    if (!one?.code || one.until < this.now()) return { state: "ended" };
    if (one.asking) return { state: "waiting" };
    one.asking = true;
    try {
      const { ok, status, data } = await this.#ask(`${one.api}/auth/cli/poll`, {
        headers: one.headers,
        body: { polling_code: one.code },
      });
      if (!ok && (status === 408 || status === 429 || status >= 500)) return { state: "waiting" };
      if (ok && ["waiting", "pending"].includes(data?.status)) return { state: "waiting" };
      this.#pending.delete(id); // The code is spent, whatever comes next.
      if (!ok || data?.status !== "success" || typeof data.refresh_token !== "string") return { state: "ended" };
      const user = await this.#who(one, data.refresh_token);
      if (!user) return { state: "failed" };
      if (!same(user, this.account)) return { state: "other" };
      const value = randomBytes(32).toString("base64url");
      const until = this.now() + KEEP_MS;
      for (const old of [...this.#sessions.keys()]) this.alive(old);
      this.#sessions.set(hash(value), { device, until, account: this.account });
      this.#save();
      return { state: "done", cookie: set(COOKIE, value, KEEP_MS / 1000) };
    } catch (error) {
      console.error("mac-bridge: sign-in", error.message);
      return { state: this.#pending.has(id) ? "waiting" : "failed" };
    } finally {
      one.asking = false;
    }
  }
  /** The account that confirmed, from cmux itself. Its session ends here. */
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
      if (!ok || typeof data?.id !== "string" || !data.id || data.is_anonymous) return null;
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
