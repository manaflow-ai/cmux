/** Shared stateless UTF-8 encoder and decoder singletons (avoid per-call allocations on hot paths). */
export const utf8Encoder = new TextEncoder();
export const utf8Decoder = new TextDecoder();
export const utf8FatalDecoder = new TextDecoder("utf-8", { fatal: true });
export const latin1Decoder = new TextDecoder("latin1");

/** Exact UTF-8 byte length of `text` using the shared `utf8Encoder`. */
export function utf8ByteLength(text: string): number {
  return utf8Encoder.encode(text).byteLength;
}

/**
 * Whether the UTF-8 encoding of `text` strictly exceeds `maxBytes`.
 * Uses the exact universal UTF-16→UTF-8 bound (`len <= utf8Bytes <= len * 3`) to answer in O(1)
 * with zero `Uint8Array` allocation for all strings clearly under or over the cap.
 */
export function utf8ExceedsBytes(text: string, maxBytes: number): boolean {
  const len = text.length;
  if (len > maxBytes) return true;
  if (len * 3 <= maxBytes) return false;
  return utf8Encoder.encode(text).byteLength > maxBytes;
}

/**
 * Returns the longest suffix `text.slice(k)` whose UTF-8 byte length is `<= maxBytes`,
 * matching `while (utf8ByteLength(text) > maxBytes) text = text.slice(1)` in O(log N) encodes.
 */
export function utf8TrimTailToBytes(text: string, maxBytes: number): { text: string; bytes: number } {
  const limit = Math.max(0, maxBytes);
  const fullBytes = utf8ByteLength(text);
  if (fullBytes <= limit) return { text, bytes: fullBytes };
  if (limit === 0) return { text: "", bytes: 0 };
  let lo = Math.max(0, text.length - limit);
  let hi = text.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (utf8ByteLength(text.slice(mid)) > limit) lo = mid + 1;
    else hi = mid;
  }
  const trimmed = text.slice(lo);
  return { text: trimmed, bytes: utf8ByteLength(trimmed) };
}
