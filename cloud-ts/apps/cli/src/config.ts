import { chmodSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

// The CLI's saved state: the default server, one token per server (a token is only ever sent to
// the server it was saved for), and the last chat this user started or sent to.

export const DEFAULT_URL = "http://127.0.0.1:4780";

type Saved = { url?: string; servers?: Record<string, { token?: string }>; last?: Record<string, string> };

export function configDir(env = process.env): string {
  return env.CLOUD_TS_CONFIG_DIR ?? join(env.XDG_CONFIG_HOME ?? join(homedir(), ".config"), "cloud-ts");
}

const file = () => join(configDir(), "config.json");

export function load(): Saved {
  try {
    return JSON.parse(readFileSync(file(), "utf8")) as Saved;
  } catch {
    return {};
  }
}

export function save(c: Saved) {
  mkdirSync(configDir(), { recursive: true, mode: 0o700 });
  writeFileSync(file(), `${JSON.stringify(c, null, 2)}\n`, { mode: 0o600 });
  chmodSync(file(), 0o600);
}

const norm = (url: string) => url.replace(/\/+$/, "");

export type Resolved = { url: string; token?: string; tokenSource: "flag" | "env" | "saved" | "none" };

/** Server and token, by precedence: flags, then CLOUD_TS_URL / CLOUD_TS_TOKEN, then what login saved. */
export function resolve(flags: Record<string, string | boolean>, env = process.env): Resolved {
  const c = load();
  const url = norm(String(flags.url ?? env.CLOUD_TS_URL ?? c.url ?? DEFAULT_URL));
  if (typeof flags["token-file"] === "string") return { url, token: readFileSync(flags["token-file"], "utf8").trim(), tokenSource: "flag" };
  if (typeof flags.token === "string") return { url, token: flags.token, tokenSource: "flag" };
  const fromEnv = env.CLOUD_TS_TOKEN ?? env.CLOUD_TS_API_TOKEN;
  if (fromEnv) return { url, token: fromEnv, tokenSource: "env" };
  const saved = c.servers?.[url]?.token;
  return saved ? { url, token: saved, tokenSource: "saved" } : { url, tokenSource: "none" };
}

export function saveLogin(url: string, token: string | undefined) {
  const c = load();
  c.url = norm(url);
  c.servers = { ...c.servers, [c.url]: token ? { token } : {} };
  save(c);
}

/** Forgets the server's token; true when there was one. */
export function clearLogin(url: string): boolean {
  const c = load();
  const had = !!c.servers?.[norm(url)]?.token;
  if (c.servers) delete c.servers[norm(url)];
  save(c);
  return had;
}

export function lastChat(url: string): string | undefined {
  return load().last?.[norm(url)];
}

export function setLastChat(url: string, threadId: string) {
  try {
    const c = load();
    c.last = { ...c.last, [norm(url)]: threadId };
    save(c);
  } catch {
    // A read-only home must not fail the command.
  }
}
