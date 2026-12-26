// What a request to mac-bridge.mjs must be, before the sign-in (signIn.mjs) says who the person is.
// None of this names a person or a device: the sign-in is the lock. This keeps everything else away
// from it.
//
//  gate    It came through `tailscale serve`, whose forwarding address holds a secret path. Without
//          it, any program or account on this machine could call the loopback port and give itself
//          the address of a device that is signed in.
//  host    It names this page's own address (a web page that points its own name at loopback does not).
//  origin  A WebSocket is opened by this very page.
//  public  It did not come from the open internet through Funnel.
//  device  Tailscale knows the device. Every device of the tailnet passes; a sign-in is good only on
//          the device that it was made on.
import { execFile } from "node:child_process";
import { createHash, timingSafeEqual } from "node:crypto";

const same = (a, b) =>
  timingSafeEqual(createHash("sha256").update(a).digest(), createHash("sha256").update(b).digest());

/** The path the page asked for, or null when the request did not come through the gate. */
export function throughGate(pathname, secret) {
  const [, given = "", ...rest] = pathname.split("/");
  return secret.length >= 32 && same(given, secret) ? `/${rest.join("/")}` : null;
}

/** Why a request is refused, or null when it may go on to the sign-in. */
export function refusal({ host, origin, upgrade, funnel }, { origins }) {
  if (!origins.some((own) => new URL(own).host === host)) return "host";
  if (funnel) return "public";
  return upgrade && !origins.includes(origin) ? "origin" : null;
}

/** The device `tailscale whois` describes, or null. */
export function deviceOf(whois) {
  const { StableID: id, Name: name } = whois?.Node ?? {};
  if (typeof id !== "string" || !/^[\w-]{1,64}$/.test(id)) return null;
  return { id, name: String(name || id).split(".")[0] };
}

const KEEP_MS = 30_000;

/** Asks Tailscale which device has an address. An answer is kept for half a minute. No answer is
 * a refusal. */
export class Devices {
  #known = new Map();
  constructor({ tailscale }) {
    this.tailscale = tailscale;
  }
  find(address) {
    if (!/^[0-9a-f.:]{3,45}$/i.test(address ?? "")) return Promise.resolve(null);
    const kept = this.#known.get(address);
    if (kept && kept.until > Date.now()) return kept.device;
    if (this.#known.size > 200) this.#known.clear();
    const device = new Promise((resolve) =>
      execFile(this.tailscale, ["whois", "--json", address], { timeout: 5000 }, (error, stdout) => {
        try {
          resolve(error ? null : deviceOf(JSON.parse(stdout)));
        } catch {
          resolve(null);
        }
      }),
    );
    this.#known.set(address, { until: Date.now() + KEEP_MS, device });
    return device;
  }
}
