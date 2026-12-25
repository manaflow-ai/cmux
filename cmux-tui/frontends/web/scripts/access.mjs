// Who may use mac-bridge.mjs. Every request must pass all of these; anything unknown is refused.
//
//  gate    It came through `tailscale serve`, whose forwarding address holds a secret path. Without
//          it, any program or account on this machine could call the loopback port and name itself
//          as anyone.
//  host    It names this page's own address (a web page that points its own name at loopback does not).
//  login   Tailscale says it is this person. Serve replaces a caller's own copy of the header, and
//          sends none for a tagged machine or a Funnel visitor.
//          A tagged machine has no login. One passes only if it is named as such, and then the cmux
//          sign-in (signIn.mjs) says who the person is.
//  device  Tailscale says it is one of the devices named here. One login is often on many machines,
//          and any program on them could reach this page.
//  origin  A WebSocket is opened by this very page.
import { execFile } from "node:child_process";
import { createHash, timingSafeEqual } from "node:crypto";

const same = (a, b) =>
  timingSafeEqual(createHash("sha256").update(a).digest(), createHash("sha256").update(b).digest());

/** The path the page asked for, or null when the request did not come through the gate. */
export function throughGate(pathname, secret) {
  const [, given = "", ...rest] = pathname.split("/");
  return secret.length >= 32 && same(given, secret) ? `/${rest.join("/")}` : null;
}

/** Why a request is refused, or null when only its device is left to check. */
export function refusal({ host, login, origin, upgrade }, { logins, origins, tagged = [] }) {
  if (!origins.some((own) => new URL(own).host === host)) return "host";
  if (login ? !logins.includes(login.toLowerCase()) : !tagged.length) return "login";
  return upgrade && !origins.includes(origin) ? "origin" : null;
}

/** The device `tailscale whois` describes, or null when it is neither one of `devices` on one of `logins`
 * nor one of the `tagged` machines. */
export function allowedDevice(whois, { logins, devices, tagged = [] }) {
  const { StableID: id, Name: name, Tags: tags } = whois?.Node ?? {};
  const login = whois?.UserProfile?.LoginName?.toLowerCase();
  const allowed = tags?.length ? tagged.includes(id) : logins.includes(login) && devices.includes(id);
  if (!allowed) return null;
  return { id, name: String(name ?? id).split(".")[0], tagged: Boolean(tags?.length) };
}

const KEEP_MS = 30_000;

/** Asks Tailscale which device has an address. An answer is kept for half a minute, so a device taken
 * out of the tailnet is out here too. No answer is a refusal. */
export class Devices {
  #known = new Map();
  constructor({ tailscale, access }) {
    Object.assign(this, { tailscale, access });
  }
  find(address) {
    if (!/^[0-9a-f.:]{3,45}$/i.test(address ?? "")) return Promise.resolve(null);
    const kept = this.#known.get(address);
    if (kept && kept.until > Date.now()) return kept.device;
    if (this.#known.size > 200) this.#known.clear();
    const device = new Promise((resolve) =>
      execFile(this.tailscale, ["whois", "--json", address], { timeout: 5000 }, (error, stdout) => {
        try {
          resolve(error ? null : allowedDevice(JSON.parse(stdout), this.access));
        } catch {
          resolve(null);
        }
      }),
    );
    this.#known.set(address, { until: Date.now() + KEEP_MS, device });
    return device;
  }
}
