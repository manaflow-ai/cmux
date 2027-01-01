// Browser bootstrap only. Native bridge and development hosts never enter this path.
// Credentials live for this page, not in URLs, host config, storage or the ACP inspector.
import { utf8Encoder } from "../../ui/utf8";
import type { RawRequest } from "./protocol/client";
import { tokenProtocols } from "./direct/hostConfig";

export type BrowserDeviceEnrollment = { accessToken: string; publicKey: string };
export type BrowserDeviceIdentity = {
  origin: string;
  cacheKey: string;
  enrollment?: BrowserDeviceEnrollment;
  credential?: string;
  /** The device key (RFD 0083): a non-extractable ECDSA P-256 key the hub bound the credential to. */
  signingKey?: CryptoKey;
  enrolling?: Promise<string>;
};

const deviceUtf8 = utf8Encoder;
let identity: BrowserDeviceIdentity | undefined;
let generation = 0;
// The hub's refusal outlives the dropped socket, until the next sign-in or sign-out.
let deviceRefusal: "device.revoked" | "device.unauthorized" | undefined;

/**
 * Why this browser must sign in before the pane can read its chats: it has no device yet
 * (`device.identity_required`), a chat the hub listed needs one (`device.required`), or the hub refused
 * the one it had (`device.revoked`, `device.unauthorized`). Each is "sign in", never a dead end
 * (Leo, 2026-11-30: "prevent the problem from being fixed at the root").
 */
export type BrowserSignInReason =
  | "device.identity_required"
  | "device.required"
  | "device.revoked"
  | "device.unauthorized";
let signInNeeded: BrowserSignInReason | undefined;
const signInListeners = new Set<() => void>();

function setSignInNeeded(next: BrowserSignInReason | undefined): void {
  if (signInNeeded === next) return;
  signInNeeded = next;
  for (const listener of signInListeners) listener();
}

/** The pane's sign-in gate reads this; undefined once the browser holds an enrollment. */
export function browserSignInNeeded(): BrowserSignInReason | undefined {
  return signInNeeded;
}

export function subscribeBrowserSignIn(listener: () => void): () => void {
  signInListeners.add(listener);
  return () => void signInListeners.delete(listener);
}

/**
 * A chat open refused for want of a device (chatUnavailable.ts `chatOpenRefusal`). On a browser pane
 * with no enrollment that refusal means "sign in": the gate opens instead of a refusal pane.
 */
export function noteBrowserChatRefusal(reason: string | undefined): void {
  if (typeof document === "undefined" || document.documentElement.dataset.cmuxBrowserPane === undefined) return;
  if (identity) return;
  if (
    reason === "device.identity_required" ||
    reason === "device.required" ||
    reason === "device.revoked" ||
    reason === "device.unauthorized"
  )
    setSignInNeeded(reason);
}

export function browserDeviceError(reason = "device.identity_required"): Error & { reason: string } {
  return Object.assign(new Error(reason), { reason });
}

/** Called by browser sign-in before the host connects. Replacing it also invalidates in-flight joins. */
export function setBrowserDeviceEnrollment(enrollment: BrowserDeviceEnrollment): void {
  clearBrowserDeviceIdentity();
  if (!enrollment.accessToken.trim() || !enrollment.publicKey.trim()) throw browserDeviceError();
  identity = {
    origin: window.location.origin,
    cacheKey: `browser-device-${++generation}`,
    enrollment: { ...enrollment },
  };
  setSignInNeeded(undefined);
}

/** Sign-out: the identity goes, and the pane asks for a new sign-in before it reads again. */
export function signOutBrowserDevice(): void {
  clearBrowserDeviceIdentity();
  setSignInNeeded("device.identity_required");
}

/** Sign-out, denial and revocation require a new explicit sign-in; reconnect never silently enrolls again. */
export function clearBrowserDeviceIdentity(): void {
  if (identity) {
    identity.enrollment = undefined;
    identity.credential = undefined;
    identity.signingKey = undefined;
    identity.enrolling = undefined;
  }
  identity = undefined;
  deviceRefusal = undefined;
}

/** Check before opening the socket, so even its listener token cannot leave this origin. */
export function prepareBrowserDevice(endpoint: URL): BrowserDeviceIdentity {
  const loc = window.location;
  let pageProtocol: string;
  let pageHost: string;
  let pageOrigin: string;
  if (
    (loc.protocol === "https:" || loc.protocol === "http:") &&
    loc.host &&
    loc.origin &&
    loc.origin !== "null" &&
    loc.href.startsWith(loc.origin) &&
    (loc.href.length === loc.origin.length || loc.href.charCodeAt(loc.origin.length) === 47)
  ) {
    pageProtocol = loc.protocol;
    pageHost = loc.host;
    pageOrigin = loc.origin;
  } else {
    const page = new URL(loc.href);
    pageProtocol = page.protocol;
    pageHost = page.host;
    pageOrigin = page.origin;
  }
  const protocol = pageProtocol === "https:" ? "wss:" : pageProtocol === "http:" ? "ws:" : undefined;
  if (
    !protocol ||
    endpoint.protocol !== protocol ||
    endpoint.host !== pageHost ||
    endpoint.username ||
    endpoint.password ||
    endpoint.search ||
    endpoint.hash
  )
    throw browserDeviceError("device.origin_mismatch");
  if (!identity || identity.origin !== pageOrigin) {
    setSignInNeeded(deviceRefusal ?? "device.identity_required");
    throw browserDeviceError(deviceRefusal);
  }
  return identity;
}

export function browserDeviceIsCurrent(device: BrowserDeviceIdentity): boolean {
  return identity === device;
}

export function invalidateBrowserDevice(
  device: BrowserDeviceIdentity | undefined,
  refusal?: "device.revoked" | "device.unauthorized",
): void {
  if (device && device === identity) {
    clearBrowserDeviceIdentity();
    deviceRefusal = refusal;
  }
}

// A sign-in cannot wait forever on the ordinary RPC progress threshold.
async function deviceRequest(request: RawRequest, method: string, params: Record<string, unknown>): Promise<any> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      request(method, params),
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(browserDeviceError("device.handshake_timeout")), 30_000);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

const BASE64_PAD_RE = /=+$/;

function bytesToBinary(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.length; i += 1) out += String.fromCharCode(bytes[i]!);
  return out;
}

const base64url = (bytes: ArrayBuffer) =>
  btoa(bytesToBinary(new Uint8Array(bytes)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(BASE64_PAD_RE, "");

/**
 * The device key the hub binds the credential to (RFD 0083, "Known gap: the device credential is a bearer"): ECDSA
 * P-256, the one signing algorithm every WebCrypto has had for years. The private half is non-extractable and lives
 * only with this page's identity, like the credential; the hub gets the raw public point.
 */
async function deviceKeyPair(): Promise<{ key: CryptoKey; deviceKey: string } | undefined> {
  const subtle = globalThis.crypto?.subtle;
  if (!subtle) return undefined;
  const pair = await subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, false, ["sign", "verify"]);
  return { key: pair.privateKey, deviceKey: base64url(await subtle.exportKey("raw", pair.publicKey)) };
}

/** Proves the key for this connection: signs the hub's nonce and the daemon's binding for it. */
async function deviceProof(request: RawRequest, credential: string, key: CryptoKey) {
  const challenge = (await deviceRequest(request, "_acpmux/device_challenge", { credential })) as {
    machineId?: unknown;
    nonce?: unknown;
    binding?: unknown;
  };
  const { machineId, nonce, binding } = challenge ?? {};
  if (typeof machineId !== "string" || typeof nonce !== "string" || typeof binding !== "string")
    throw browserDeviceError("device.unauthorized");
  const message = deviceUtf8.encode(`cmux-device-hello/v1\n${machineId}\n${nonce}\n${binding}`);
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, message);
  return { credential, nonce, signature: base64url(signature) };
}

/** Enrollment and hello use the actual client's socket; every fresh socket presents hello anew. */
export async function connectBrowserDevice(device: BrowserDeviceIdentity, request: RawRequest): Promise<void> {
  const current = () => {
    if (!browserDeviceIsCurrent(device)) throw browserDeviceError();
  };
  current();
  try {
    if (!device.credential) {
      if (!device.enrolling) {
        const enrollment = device.enrollment;
        if (!enrollment) throw browserDeviceError();
        device.enrollment = undefined;
        device.enrolling = (async () => {
          const pair = await deviceKeyPair();
          const params = pair ? { ...enrollment, deviceKey: pair.deviceKey } : enrollment;
          const result = (await deviceRequest(request, "_acpmux/device_enroll", params)) as {
            credential?: unknown;
          };
          current();
          if (typeof result?.credential !== "string" || !result.credential.startsWith("cmm_"))
            throw browserDeviceError("device.enroll_refused");
          device.credential = result.credential;
          device.signingKey = pair?.key;
          return result.credential;
        })();
      }
      await device.enrolling;
    }
    current();
    const credential = device.credential!;
    // A daemon from before the proof has no challenge; it also enrolled without the key, so the bearer hello stands.
    const hello = device.signingKey
      ? await deviceProof(request, credential, device.signingKey).catch((error) => {
          if ((error as { code?: unknown } | null)?.code === -32601) return { credential };
          throw error;
        })
      : { credential };
    current();
    const result = (await deviceRequest(request, "_acpmux/device_hello", hello)) as {
      auth?: unknown;
    };
    current();
    if (result?.auth !== "webDevice") throw browserDeviceError("device.unauthorized");
  } catch (error) {
    // Once enrolled, an ordinary disconnect retains the identity for the next socket. A
    // refused identity does not; an uncertain enrollment must not mint devices on a retry loop.
    const reason = (error as { reason?: unknown } | null)?.reason;
    const code = (error as { code?: unknown } | null)?.code;
    if (
      !device.credential ||
      typeof code === "number" ||
      (typeof reason === "string" && reason.startsWith("device.") && reason !== "device.handshake_timeout")
    )
      invalidateBrowserDevice(device);
    throw error;
  }
}

/** The `/app/` listener link the sign-in socket uses (browser/host.ts); never stored past the page. */
let signInLink: { endpoint: string; token: string } | undefined;

export function setBrowserSignInLink(link: { endpoint: string; token: string } | undefined): void {
  signInLink = link ? { ...link } : undefined;
}

export type BrowserSignInFlow = {
  /** Emails a code to `email` (`_acpmux/browser_sign_in_start`). */
  start(email: string): Promise<void>;
  /** Trades the code for this browser's access token and enrolls it (`_acpmux/browser_sign_in_complete`). */
  complete(code: string): Promise<void>;
  close(): void;
};

/** A sign-in refusal: the daemon's fixed `reason` (web_device.rs `sign_in_refused`, `unconfigured`). */
export type BrowserSignInError = Error & { reason: string };

function signInError(reason: string): BrowserSignInError {
  return Object.assign(new Error(reason), { reason });
}

const base64 = (bytes: Uint8Array) => btoa(bytesToBinary(bytes));

/**
 * The person's email-code sign-in on its own socket to this daemon's `/app/ws` (web_device.rs header):
 * one pending sign-in per connection, so start and complete share it. The access token it answers goes
 * straight to `setBrowserDeviceEnrollment`; the pane's own socket then enrolls and says hello.
 */
export function openBrowserSignIn(
  openSocket: (url: string, protocols: string[]) => WebSocket = (url, protocols) => new WebSocket(url, protocols),
): BrowserSignInFlow {
  let socket: WebSocket | undefined;
  let opened: Promise<WebSocket> | undefined;
  let nextId = 0;
  const pending = new Map<number, { resolve(value: unknown): void; reject(error: unknown): void }>();
  // The enrollment's machine key: 32 bytes in standard base64 (cmux-stack-auth `BrowserSignIn::start`).
  const publicKey = base64(crypto.getRandomValues(new Uint8Array(32)));
  const failAll = (reason: string) => {
    for (const waiter of pending.values()) waiter.reject(signInError(reason));
    pending.clear();
  };
  const connect = () => {
    if (opened) return opened;
    const link = signInLink;
    if (!link) return Promise.reject(signInError("signin.no_link"));
    opened = new Promise<WebSocket>((resolve, reject) => {
      const next = openSocket(link.endpoint, tokenProtocols(link.token));
      socket = next;
      next.onopen = () => resolve(next);
      next.onerror = () => reject(signInError("signin.unreachable"));
      next.onclose = () => {
        opened = undefined;
        socket = undefined;
        failAll("signin.unreachable");
        reject(signInError("signin.unreachable"));
      };
      next.onmessage = (message) => {
        if (typeof message.data !== "string") return;
        let reply: { id?: unknown; result?: unknown; error?: { data?: { reason?: unknown }; message?: unknown } };
        try {
          reply = JSON.parse(message.data);
        } catch {
          return;
        }
        if (typeof reply.id !== "number") return;
        const waiter = pending.get(reply.id);
        if (!waiter) return;
        pending.delete(reply.id);
        if (reply.error) {
          const reason = reply.error.data?.reason;
          waiter.reject(signInError(typeof reason === "string" ? reason : "signin.failed"));
        } else waiter.resolve(reply.result);
      };
    });
    return opened;
  };
  const call = async (method: string, params: Record<string, unknown>) => {
    const open = await connect();
    const id = ++nextId;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      return await new Promise<unknown>((resolve, reject) => {
        pending.set(id, { resolve, reject });
        timer = setTimeout(() => {
          pending.delete(id);
          reject(signInError("signin.timeout"));
        }, 30_000);
        open.send(JSON.stringify({ jsonrpc: "2.0", id, method, params }));
      });
    } finally {
      if (timer !== undefined) clearTimeout(timer);
    }
  };
  return {
    async start(email) {
      await call("_acpmux/browser_sign_in_start", { email: email.trim(), publicKey });
    },
    async complete(code) {
      const result = (await call("_acpmux/browser_sign_in_complete", { code: code.trim() })) as {
        accessToken?: unknown;
        publicKey?: unknown;
      };
      if (typeof result?.accessToken !== "string" || typeof result.publicKey !== "string")
        throw signInError("signin.failed");
      setBrowserDeviceEnrollment({ accessToken: result.accessToken, publicKey: result.publicKey });
      this.close();
    },
    close() {
      failAll("signin.closed");
      const open = socket;
      socket = undefined;
      opened = undefined;
      if (open) {
        open.onclose = null;
        open.close();
      }
    },
  };
}
