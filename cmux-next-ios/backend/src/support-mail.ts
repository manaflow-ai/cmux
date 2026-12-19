/**
 * Support chat mail (PROTOCOL.md "Support chat"): the reply token in the notification's Reply-To, reading the
 * text of an inbound reply, and cutting it down to what the agent wrote (no quoted history, no signature).
 * Pure functions: src/support.ts sends and receives.
 */

const B32 = "abcdefghijklmnopqrstuvwxyz234567"
/** Characters of the HMAC in a token: 110 bits, so the address stays under the 64-character local part limit. */
const MAC_CHARS = 22
const TOKEN = /^support\+([0-9a-f]{32})-([a-z2-7]{22})@(.+)$/

const base32 = (bytes: Uint8Array): string => {
  let out = ""
  let bits = 0
  let value = 0
  for (const b of bytes) {
    value = (value << 8) | b
    bits += 8
    while (bits >= 5) {
      out += B32[(value >>> (bits - 5)) & 31]
      bits -= 5
    }
  }
  if (bits > 0) out += B32[(value << (5 - bits)) & 31]
  return out
}

/** Constant-time string equality: every byte is compared whatever differs first. */
export const sameSecret = (a: string, b: string): boolean => {
  const x = new TextEncoder().encode(a)
  const y = new TextEncoder().encode(b)
  let diff = x.length ^ y.length
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0)
  return diff === 0
}

const mac = async (secret: string, threadHex: string): Promise<string> => {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"])
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`cmux-support-reply:v1:${threadHex}`)))
  return base32(sig).slice(0, MAC_CHARS)
}

const hexOf = (threadId: string) => threadId.toLowerCase().replace(/-/g, "")
const uuidOf = (hex: string) => `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`

/** `support+<thread hex>-<hmac>@<domain>`: a reply to it can only name the thread it was made for. */
export const replyAddress = async (secret: string, domain: string, threadId: string): Promise<string> => {
  const hex = hexOf(threadId)
  return `support+${hex}-${await mac(secret, hex)}@${domain.toLowerCase()}`
}

/** The thread id a reply address names, or null when it is not one this secret made (or names another domain). */
export const verifyReplyAddress = async (secret: string, domain: string, address: string): Promise<string | null> => {
  const m = TOKEN.exec(address.trim().toLowerCase())
  if (!m) return null
  const [, hex, given, to] = m as unknown as [string, string, string, string]
  if (to !== domain.toLowerCase()) return null
  return sameSecret(await mac(secret, hex), given) ? uuidOf(hex) : null
}

/** The bare address of `Name <a@b>` or `a@b`, lowercase. */
export const bareAddress = (v: string): string => (/<([^>]+)>/.exec(v)?.[1] ?? v).trim().toLowerCase()

// MARK: MIME

/** Bytes as a string of char codes 0..255, so header and boundary parsing never mangles a byte. */
const binary = (bytes: Uint8Array): string => {
  let s = ""
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return s
}
const bytesOf = (bin: string): Uint8Array => Uint8Array.from(bin, (c) => c.charCodeAt(0) & 0xff)

interface Part {
  headers: Map<string, string>
  body: string
}

const splitPart = (raw: string): Part => {
  const at = raw.search(/\r?\n\r?\n/)
  const head = at < 0 ? raw : raw.slice(0, at)
  const body = at < 0 ? "" : raw.slice(at).replace(/^\r?\n\r?\n/, "")
  const headers = new Map<string, string>()
  // Unfold continuation lines, then one header per line.
  for (const line of head.replace(/\r?\n[ \t]+/g, " ").split(/\r?\n/)) {
    const i = line.indexOf(":")
    if (i > 0) headers.set(line.slice(0, i).trim().toLowerCase(), line.slice(i + 1).trim())
  }
  return { headers, body }
}

/** `text/plain; charset="utf-8"` to its type and parameters. */
const contentType = (v: string | undefined): { type: string; params: Map<string, string> } => {
  const [type, ...rest] = (v ?? "text/plain").split(";")
  const params = new Map<string, string>()
  for (const p of rest) {
    const i = p.indexOf("=")
    if (i > 0) params.set(p.slice(0, i).trim().toLowerCase(), p.slice(i + 1).trim().replace(/^"(.*)"$/, "$1"))
  }
  return { type: (type ?? "text/plain").trim().toLowerCase(), params }
}

const decodeBody = (p: Part, charset: string): string => {
  const cte = (p.headers.get("content-transfer-encoding") ?? "").toLowerCase()
  let bytes: Uint8Array
  if (cte === "base64") {
    try {
      bytes = bytesOf(atob(p.body.replace(/[^A-Za-z0-9+/=]/g, "")))
    } catch {
      bytes = new Uint8Array()
    }
  } else if (cte === "quoted-printable") {
    bytes = bytesOf(p.body.replace(/=\r?\n/g, "").replace(/=([0-9A-Fa-f]{2})/g, (_, h: string) => String.fromCharCode(parseInt(h, 16))))
  } else bytes = bytesOf(p.body)
  try {
    return new TextDecoder(charset || "utf-8").decode(bytes)
  } catch {
    return new TextDecoder("utf-8").decode(bytes)
  }
}

/** The first text/plain and text/html parts that are not attachments, depth first. */
const findText = (p: Part, out: { plain?: string; html?: string }, depth = 0) => {
  if (depth > 8) return
  const { type, params } = contentType(p.headers.get("content-type"))
  if (type.startsWith("multipart/")) {
    const boundary = params.get("boundary")
    if (!boundary) return
    const pieces = p.body.split(new RegExp(`(?:^|\\r?\\n)--${boundary.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}(?:--)?[ \\t]*(?:\\r?\\n|$)`))
    // The first piece is the preamble; an empty piece is the space after the closing boundary.
    for (const piece of pieces.slice(1)) if (piece.trim()) findText(splitPart(piece), out, depth + 1)
    return
  }
  if ((p.headers.get("content-disposition") ?? "").toLowerCase().startsWith("attachment")) return
  if (type === "text/plain" && out.plain === undefined) out.plain = decodeBody(p, params.get("charset") ?? "utf-8")
  else if (type === "text/html" && out.html === undefined) out.html = decodeBody(p, params.get("charset") ?? "utf-8")
}

const ENTITIES: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " " }
/** Visible text of an HTML reply, without the quoted part Gmail and Apple Mail mark up. */
export const htmlText = (html: string): string =>
  html
    // Gmail's quote and Apple Mail's cited block hold the history: everything from the first one is history.
    .replace(/<div[^>]*class="[^"]*gmail_quote[^"]*"[\s\S]*$/i, "")
    .replace(/<blockquote[\s\S]*$/i, "")
    .replace(/<(style|script|head)[\s\S]*?<\/\1>/gi, "")
    .replace(/<br\s*\/?>/gi, "\n")
    .replace(/<\/(p|div|li|tr|h[1-6])>/gi, "\n")
    .replace(/<[^>]+>/g, "")
    .replace(/&(#\d+|#x[0-9a-f]+|[a-z]+);/gi, (m, e: string) =>
      e.startsWith("#x") || e.startsWith("#X") ? String.fromCodePoint(parseInt(e.slice(2), 16)) : e.startsWith("#") ? String.fromCodePoint(Number(e.slice(1))) : (ENTITIES[e.toLowerCase()] ?? m)
    )

/** The text a person wrote in a raw RFC 5322 message: its text/plain part, else its HTML as text. */
export const messageText = (raw: Uint8Array): string => {
  const out: { plain?: string; html?: string } = {}
  findText(splitPart(binary(raw)), out)
  return out.plain ?? (out.html !== undefined ? htmlText(out.html) : "")
}

/** The Message-ID header of a raw message, or null. */
export const messageId = (raw: Uint8Array): string | null => splitPart(binary(raw.subarray(0, 65536))).headers.get("message-id") ?? null

// MARK: Reply text

/** Attribution lines: "On <date>, <name> <address> wrote:" (Apple Mail, iOS, Gmail) and a few other languages. */
const ATTRIBUTION_START = /^\s*(On|Am|Le|El|Il|Op|Em)\s/
const ATTRIBUTION_END = /(wrote|schrieb|a écrit|escribió|ha scritto|schreef|escreveu)\s*:\s*$/i
const OUTLOOK_DIVIDER = /^\s*(-{2,}\s*(Original Message|Forwarded message)\s*-{2,}|_{10,})\s*$/i
const SIGNATURE = /^-- ?$/
const SENT_FROM = /^\s*(Sent from my (iPhone|iPad|Mac|Android|phone|mobile)|Sent from (Mail|Outlook) for|Get Outlook for|Sent with Proton Mail|Sent via )/i

/**
 * What the agent wrote: everything before the first attribution line ("On ... wrote:", even when Gmail wraps it
 * over up to four lines), Outlook divider or "From:"/"Sent:" header block, signature delimiter ("-- ") or
 * "Sent from my iPhone"; any other quoted (">") line is dropped too.
 */
export const stripReply = (text: string): string => {
  const lines = text.replace(/\r\n?/g, "\n").split("\n")
  let end = lines.length
  for (let i = 0; i < lines.length && end === lines.length; i++) {
    const line = lines[i]!
    if (SIGNATURE.test(line) || SENT_FROM.test(line) || OUTLOOK_DIVIDER.test(line)) end = i
    else if (ATTRIBUTION_START.test(line)) {
      // The attribution may wrap: its end is within the next three lines.
      for (let j = i; j < Math.min(lines.length, i + 4); j++) {
        if (ATTRIBUTION_END.test(lines[j]!)) {
          end = i
          break
        }
        if (j > i && lines[j]!.trim() === "") break
      }
    } else if (/^\s*From:\s/i.test(line) && lines.slice(i + 1, i + 5).some((l) => /^\s*(Sent|Date):\s/i.test(l))) end = i
    else if (/^\s*>/.test(line) && lines.slice(i).every((l) => l.trim() === "" || /^\s*>/.test(l))) end = i
  }
  return lines
    .slice(0, end)
    .filter((l) => !/^\s*>/.test(l))
    .join("\n")
    .replace(/[ \t]+$/gm, "")
    .trim()
}
