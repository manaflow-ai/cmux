// How a link in a reply reads (Leo 2026-10-20, "did we fix this nonsense yet"): an agent's bare
// `http://127.0.0.1:47811?token=…` printed its secret in full in a full-width card. A link now reads
// as text, its secret-looking query values as `•••`; the href keeps the real address, so a click
// still opens it. A local or private address is never dressed as a site (no chip, no preview).

/// The mask a secret value reads as.
export const REDACTED = "•••";

// A query or fragment parameter whose name, or one of its `_`/`-`/`.` parts, names a secret.
const SECRET_PART =
  /^(?:token|tokens|key|apikey|secret|auth|authorization|sig|signature|hmac|password|passwd|pwd|code|credential|credentials|session|sessionid|sid|jwt|otp|nonce)$/i;
// A name that ends in a secret word, run together (`accesstoken`, `clientSecret`, `xsignature`).
const SECRET_NAME =
  /(?:token|secret|passw(?:or)?d|apikey|privatekey|authcode|signature|credentials?|sessionid|sessid)$/i;

/// Whether a query parameter named `name` holds a secret (`token`, `api_key`, `X-Amz-Signature`,
/// `client_secret`, `code`).
const USERINFO_PASS_RE = /^([a-z][\w+.-]*:\/\/[^/?#@\s:]*):[^/?#@\s]+@/i;
const QUERY_PARAM_RE = /([?&#;])([^=&#;\s]+)=([^&#;\s]*)/g;
const IPV4_MAPPED_RE = /^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/;
const IPV6_ULA_RE = /^f[cd][0-9a-f]{2}:/;
const IPV6_LINK_LOCAL_RE = /^fe[89ab][0-9a-f]:/;
const PRIVATE_TLD_RE = /\.(?:localhost|local|internal|lan|home\.arpa)$/;
const IPV4_RE = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;

function isParamDelimiter(code: number): boolean {
  // `_`, `.`, `-`, `[`, `]`
  return code === 95 || code === 46 || code === 45 || code === 91 || code === 93;
}

export function isSecretParam(name: string): boolean {
  const decoded = safeDecode(name);
  if (SECRET_NAME.test(decoded)) return true;
  const len = decoded.length;
  let i = 0;
  while (i < len) {
    while (i < len && isParamDelimiter(decoded.charCodeAt(i))) i += 1;
    const start = i;
    while (i < len && !isParamDelimiter(decoded.charCodeAt(i))) i += 1;
    if (i > start && SECRET_PART.test(start === 0 && i === len ? decoded : decoded.slice(start, i))) return true;
  }
  return false;
}

/// `text` with the values of its secret-looking query and fragment parameters, and a password in
/// its user info, shown as `•••`. Everything else stays as written (no normalizing), so the shown
/// address still matches the reply.
export function redactUrlText(text: string): string {
  const masked = text.includes("@") ? text.replace(USERINFO_PASS_RE, `$1:${REDACTED}@`) : text;
  const q = masked.indexOf("?");
  const h = masked.indexOf("#");
  const at = q < 0 ? h : h < 0 ? q : Math.min(q, h);
  if (at < 0) return masked;
  if (masked.indexOf("=", at + 1) < 0) return masked;
  const tail = masked
    .slice(at)
    .replace(QUERY_PARAM_RE, (whole, lead: string, name: string, value: string) =>
      value && isSecretParam(name) ? `${lead}${name}=${REDACTED}` : whole,
    );
  return masked.slice(0, at) + tail;
}

/// Whether `href` is a web address on this machine or a private network: localhost (and
/// `*.localhost`), loopback, 0.0.0.0, RFC 1918, link-local, CGNAT, `.local`/`.internal`/`.lan`,
/// single-label names, and IPv6 loopback, unique-local, link-local and IPv4-mapped. Such a page is a
/// dev server or a device, never a site to preview. An address with no host (`mailto:`) is not one.
const FAST_DOMAIN_URL_RE =
  /^https?:\/\/((?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?:[/?#]|$)/i;

export function isPrivateUrl(href: string): boolean {
  let host: string;
  const fast = FAST_DOMAIN_URL_RE.exec(href);
  if (fast) {
    host = fast[1]!.toLowerCase();
  } else {
    try {
      host = new URL(href).hostname.toLowerCase();
    } catch {
      return false;
    }
  }
  if (host.charCodeAt(host.length - 1) === 46) host = host.slice(0, -1);
  if (host.charCodeAt(0) === 91 && host.charCodeAt(host.length - 1) === 93) {
    const v6 = host.slice(1, -1);
    // An IPv4-mapped address (`[::ffff:127.0.0.1]`, which URL writes as `[::ffff:7f00:1]`).
    const mapped = IPV4_MAPPED_RE.exec(v6);
    if (mapped) {
      const hi = parseInt(mapped[1]!, 16);
      const lo = parseInt(mapped[2]!, 16);
      return isPrivateUrl(`http://${hi >> 8}.${hi & 255}.${lo >> 8}.${lo & 255}/`);
    }
    return v6 === "::1" || v6 === "::" || IPV6_ULA_RE.test(v6) || IPV6_LINK_LOCAL_RE.test(v6);
  }
  if (!host) return false;
  // A single-label name (`http://mymac/`) is on the local network; `.internal` is a private zone.
  if (host === "localhost" || !host.includes(".")) return true;
  if (PRIVATE_TLD_RE.test(host)) return true;
  const c0 = host.charCodeAt(0);
  if (c0 < 48 || c0 > 57) return false;
  const v4 = IPV4_RE.exec(host);
  if (!v4) return false;
  const a = Number(v4[1]);
  const b = Number(v4[2]);
  return (
    a === 127 ||
    a === 10 ||
    a === 0 ||
    (a === 192 && b === 168) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 169 && b === 254) ||
    (a === 100 && b >= 64 && b <= 127)
  );
}

function safeDecode(text: string): string {
  if (!text.includes("%")) return text;
  try {
    return decodeURIComponent(text);
  } catch {
    return text;
  }
}
