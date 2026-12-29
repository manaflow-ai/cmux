// SHA-256, synchronously: the id acpmux names a sent image by (hub/prompt_images.rs), when the
// echo of a prompt arrives before the pane's own asynchronous hash of it (imageEntries.ts
// matchSentImages). Only that rare path calls it, on the few images it cannot pair otherwise.

const K = new Int32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
  0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
  0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
  0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
  0xc67178f2,
]);

const H = new Int32Array(8);
const W = new Int32Array(64);
const TAIL = new Uint8Array(128);
// Reusable chunk buffer for 4-char fast-path base64 decoding (1536 = 24 * 64 = 512 * 3 bytes).
const B64_BUF = new Uint8Array(1536);
const HEX_BYTES: string[] = [];
for (let i = 0; i < 256; i++) HEX_BYTES.push(i.toString(16).padStart(2, "0"));

// WHATWG forgiving-base64 decode table: 0..63 data, -2 ASCII whitespace, -3 padding "=", -1 invalid.
const B64_DEC = new Int8Array(128).fill(-1);
for (let i = 0; i < 26; i++) {
  B64_DEC[65 + i] = i;
  B64_DEC[97 + i] = 26 + i;
}
for (let i = 0; i < 10; i++) B64_DEC[48 + i] = 52 + i;
B64_DEC[43] = 62;
B64_DEC[47] = 63;
B64_DEC[61] = -3;
B64_DEC[9] = -2;
B64_DEC[10] = -2;
B64_DEC[12] = -2;
B64_DEC[13] = -2;
B64_DEC[32] = -2;

function resetHash(): void {
  H[0] = 0x6a09e667;
  H[1] = 0xbb67ae85 | 0;
  H[2] = 0x3c6ef372;
  H[3] = 0xa54ff53a | 0;
  H[4] = 0x510e527f;
  H[5] = 0x9b05688c | 0;
  H[6] = 0x1f83d9ab;
  H[7] = 0x5be0cd19;
}

function compressBlocks(src: Uint8Array, start: number, end: number): void {
  const k = K;
  const w = W;
  let h0 = H[0]!;
  let h1 = H[1]!;
  let h2 = H[2]!;
  let h3 = H[3]!;
  let h4 = H[4]!;
  let h5 = H[5]!;
  let h6 = H[6]!;
  let h7 = H[7]!;
  for (let offset = start; offset < end; offset += 64) {
    let p = offset;
    for (let t = 0; t < 16; t++, p += 4) {
      w[t] = (src[p]! << 24) | (src[p + 1]! << 16) | (src[p + 2]! << 8) | src[p + 3]!;
    }
    for (let t = 16; t < 64; t++) {
      const x = w[t - 15]!;
      const y = w[t - 2]!;
      w[t] =
        (w[t - 16]! +
          (((x >>> 7) | (x << 25)) ^ ((x >>> 18) | (x << 14)) ^ (x >>> 3)) +
          w[t - 7]! +
          (((y >>> 17) | (y << 15)) ^ ((y >>> 19) | (y << 13)) ^ (y >>> 10))) |
        0;
    }
    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;
    let f = h5;
    let g = h6;
    let h = h7;
    for (let t = 0; t < 64; t++) {
      const t1 =
        (h +
          (((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))) +
          ((e & f) ^ (~e & g)) +
          k[t]! +
          w[t]!) |
        0;
      const t2 =
        ((((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))) +
          ((a & b) ^ (a & c) ^ (b & c))) |
        0;
      h = g;
      g = f;
      f = e;
      e = (d + t1) | 0;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) | 0;
    }
    h0 = (h0 + a) | 0;
    h1 = (h1 + b) | 0;
    h2 = (h2 + c) | 0;
    h3 = (h3 + d) | 0;
    h4 = (h4 + e) | 0;
    h5 = (h5 + f) | 0;
    h6 = (h6 + g) | 0;
    h7 = (h7 + h) | 0;
  }
  H[0] = h0;
  H[1] = h1;
  H[2] = h2;
  H[3] = h3;
  H[4] = h4;
  H[5] = h5;
  H[6] = h6;
  H[7] = h7;
}

function finalizeTail(rem: number, totalLength: number): string {
  const tailLen = rem + 9 <= 64 ? 64 : 128;
  TAIL[rem] = 0x80;
  TAIL.fill(0, rem + 1, tailLen - 8);
  const hi = Math.floor(totalLength / 0x20000000);
  const lo = (totalLength << 3) >>> 0;
  TAIL[tailLen - 8] = (hi >>> 24) & 0xff;
  TAIL[tailLen - 7] = (hi >>> 16) & 0xff;
  TAIL[tailLen - 6] = (hi >>> 8) & 0xff;
  TAIL[tailLen - 5] = hi & 0xff;
  TAIL[tailLen - 4] = (lo >>> 24) & 0xff;
  TAIL[tailLen - 3] = (lo >>> 16) & 0xff;
  TAIL[tailLen - 2] = (lo >>> 8) & 0xff;
  TAIL[tailLen - 1] = lo & 0xff;
  compressBlocks(TAIL, 0, tailLen);
  let out = "";
  for (let i = 0; i < 8; i++) {
    const v = H[i]!;
    out +=
      HEX_BYTES[(v >>> 24) & 0xff]! +
      HEX_BYTES[(v >>> 16) & 0xff]! +
      HEX_BYTES[(v >>> 8) & 0xff]! +
      HEX_BYTES[v & 0xff]!;
  }
  return out;
}

/// The lowercase hex SHA-256 of `bytes`.
export function sha256Hex(bytes: Uint8Array): string {
  const length = bytes.length;
  resetHash();
  const fullEnd = length & ~63;
  if (fullEnd > 0) compressBlocks(bytes, 0, fullEnd);
  const rem = length - fullEnd;
  for (let i = 0; i < rem; i++) TAIL[i] = bytes[fullEnd + i]!;
  return finalizeTail(rem, length);
}

/// The acpmux id of a `data:` URL's bytes, or undefined when it is not base64 data.
export function dataUrlSha256(src: string): string | undefined {
  const comma = src.indexOf(",");
  if (comma < 12 || !src.startsWith("data:") || !src.startsWith(";base64", comma - 7)) return undefined;
  resetHash();
  const len = src.length;
  let i = comma + 1;
  let blockPos = 0;
  let totalBytes = 0;
  let nonWs = 0;
  // Fast 4-char -> 3-byte loop for clean base64 (no whitespace or padding in the main body).
  while (i + 3 < len) {
    const c0 = src.charCodeAt(i);
    const c1 = src.charCodeAt(i + 1);
    const c2 = src.charCodeAt(i + 2);
    const c3 = src.charCodeAt(i + 3);
    if ((c0 | c1 | c2 | c3) >= 128) break;
    const v0 = B64_DEC[c0]!;
    const v1 = B64_DEC[c1]!;
    const v2 = B64_DEC[c2]!;
    const v3 = B64_DEC[c3]!;
    if ((v0 | v1 | v2 | v3) < 0) break;
    const triple = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
    B64_BUF[blockPos] = (triple >>> 16) & 0xff;
    B64_BUF[blockPos + 1] = (triple >>> 8) & 0xff;
    B64_BUF[blockPos + 2] = triple & 0xff;
    blockPos += 3;
    totalBytes += 3;
    nonWs += 4;
    i += 4;
    if (blockPos === 1536) {
      compressBlocks(B64_BUF, 0, 1536);
      blockPos = 0;
    }
  }
  const fullChunks = blockPos & ~63;
  if (fullChunks > 0) compressBlocks(B64_BUF, 0, fullChunks);
  let tailPos = blockPos - fullChunks;
  for (let k = 0; k < tailPos; k++) TAIL[k] = B64_BUF[fullChunks + k]!;

  // Slow/tail path handles whitespace, padding, and short trailing groups identically to WHATWG atob.
  let acc = 0;
  let bits = 0;
  let padCount = 0;
  for (; i < len; i++) {
    const code = src.charCodeAt(i);
    if (code >= 128) return undefined;
    const val = B64_DEC[code]!;
    if (val >= 0) {
      if (padCount > 0) return undefined;
      nonWs += 1;
      acc = (acc << 6) | val;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        TAIL[tailPos++] = (acc >>> bits) & 0xff;
        totalBytes += 1;
        if (tailPos === 64) {
          compressBlocks(TAIL, 0, 64);
          tailPos = 0;
        }
      }
    } else if (val === -3) {
      padCount += 1;
      nonWs += 1;
      if (padCount > 2) return undefined;
    } else if (val !== -2) {
      return undefined;
    }
  }
  if (padCount > 0) {
    if ((nonWs & 3) !== 0) return undefined;
  } else if ((nonWs & 3) === 1) {
    return undefined;
  }
  return finalizeTail(tailPos, totalBytes);
}
