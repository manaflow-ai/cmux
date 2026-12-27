/** Shared stateless UTF-8 encoder and decoder singletons (avoid per-call allocations on hot paths). */
export const utf8Encoder = new TextEncoder();
export const utf8Decoder = new TextDecoder();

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
