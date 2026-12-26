import { createHash } from "node:crypto";

// The Mac's end of a circuit, for web-hosted.test.ts: a Noise_XX_25519_ChaChaPoly_BLAKE2s
// responder written from the Noise specification, so that the page's own client and key do real
// handshakes. cmux's own Mac end is tested with the same client in cmux-tui/crates/acpmux/tests/hub_carrier_web.

type Bytes = Uint8Array<ArrayBuffer>;
const cat = (...parts: Uint8Array[]): Bytes => new Uint8Array(Buffer.concat(parts));
const hash = (...parts: Uint8Array[]): Bytes => new Uint8Array(createHash("blake2s256").update(cat(...parts)).digest());
function hmac(key: Uint8Array, data: Uint8Array): Bytes {
  const block = new Uint8Array(64);
  block.set(key);
  return hash(block.map((b) => b ^ 0x5c), hash(block.map((b) => b ^ 0x36), data));
}
function hkdf(ck: Uint8Array, ikm: Uint8Array): [Bytes, Bytes] {
  const temp = hmac(ck, ikm);
  const first = hmac(temp, Uint8Array.of(1));
  return [first, hmac(temp, cat(first, Uint8Array.of(2)))];
}
// ChaCha20-Poly1305 of RFC 8439, which Bun's node:crypto does not have. Slow and not constant in time: a test's.
function chacha(key: Uint8Array, n: number, block: number): Bytes {
  const rotate = (v: number, by: number) => (v << by) | (v >>> (32 - by));
  const k = new DataView(cat(key).buffer);
  const start = new Uint32Array(16);
  start.set([0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]);
  for (let i = 0; i < 8; i++) start[4 + i] = k.getUint32(i * 4, true);
  start.set([block, 0, n, 0], 12);
  const s = start.slice();
  const turn = (a: number, b: number, c: number, d: number) => {
    const half = (x: number, y: number, z: number, by: number) => {
      s[x] = s[x]! + s[y]!;
      s[z] = rotate(s[z]! ^ s[x]!, by);
    };
    half(a, b, d, 16);
    half(c, d, b, 12);
    half(a, b, d, 8);
    half(c, d, b, 7);
  };
  for (let round = 0; round < 10; round++) {
    for (let i = 0; i < 4; i++) turn(i, i + 4, i + 8, i + 12);
    for (let i = 0; i < 4; i++) turn(i, ((i + 1) % 4) + 4, ((i + 2) % 4) + 8, ((i + 3) % 4) + 12);
  }
  const out = new DataView(new ArrayBuffer(64));
  s.forEach((v, i) => out.setUint32(i * 4, v + start[i]!, true));
  return new Uint8Array(out.buffer);
}
const little = (b: Uint8Array) => b.reduceRight((sum, x) => (sum << 8n) | BigInt(x), 0n);
function tag(key: Uint8Array, n: number, ad: Uint8Array, sealed: Uint8Array): Bytes {
  const once = chacha(key, n, 0);
  const r = little(once.subarray(0, 16)) & 0x0ffffffc0ffffffc0ffffffc0fffffffn;
  const lengths = new DataView(new ArrayBuffer(16));
  lengths.setUint32(0, ad.length, true);
  lengths.setUint32(8, sealed.length, true);
  const pad = (b: Uint8Array) => new Uint8Array((16 - (b.length % 16)) % 16);
  const all = cat(ad, pad(ad), sealed, pad(sealed), new Uint8Array(lengths.buffer));
  let sum = 0n;
  for (let at = 0; at < all.length; at += 16) sum = ((sum + little(all.subarray(at, at + 16)) + (1n << 128n)) * r) % ((1n << 130n) - 5n);
  sum += little(once.subarray(16, 32));
  return Uint8Array.from({ length: 16 }, (_, i) => Number((sum >> BigInt(8 * i)) & 0xffn));
}
const stream = (key: Uint8Array, n: number, data: Uint8Array): Bytes => {
  const out = cat(data);
  for (let at = 0; at < out.length; at += 64) {
    const pad = chacha(key, n, at / 64 + 1);
    for (let i = at; i < Math.min(at + 64, out.length); i++) out[i] = out[i]! ^ pad[i - at]!;
  }
  return out;
};
function seal(key: Uint8Array, n: number, ad: Uint8Array, plain: Uint8Array): Bytes {
  const body = stream(key, n, plain);
  return cat(body, tag(key, n, ad, body));
}
function open(key: Uint8Array, n: number, ad: Uint8Array, sealed: Uint8Array): Bytes {
  const body = sealed.subarray(0, -16);
  if (Buffer.compare(tag(key, n, ad, body), sealed.subarray(-16))) throw new Error("a record does not open");
  return stream(key, n, body);
}
export type Pair = { privateKey: CryptoKey; raw: Bytes };
export async function pair(): Promise<Pair> {
  const made = (await crypto.subtle.generateKey({ name: "X25519" }, false, ["deriveBits"])) as CryptoKeyPair;
  return { privateKey: made.privateKey, raw: new Uint8Array(await crypto.subtle.exportKey("raw", made.publicKey)) };
}
async function dh(mine: Pair, theirs: Uint8Array): Promise<Bytes> {
  const key = await crypto.subtle.importKey("raw", new Uint8Array(theirs), { name: "X25519" }, false, []);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: "X25519", public: key }, mine.privateKey, 256));
}

const text = (b: Uint8Array) => new TextDecoder().decode(b);
const bytes = (s: string) => new TextEncoder().encode(s);
/** The socket as the page's stub gives it: what the page sends arrives in `hear`, and `say` answers. */
export type Wire = { say(record: Bytes): void; close(code: number): void };
export type MacOptions = {
  admits: (browser: string) => boolean;
  service?: string;
  command: (m: Record<string, unknown>, mac: FakeMac) => void;
};

export class FakeMac {
  browser = "";
  hello = "";
  private step = 0;
  private h: Bytes = hash(bytes("Noise_XX_25519_ChaChaPoly_BLAKE2s"));
  private ck = this.h;
  private k: Bytes | null = null;
  private n = 0;
  private e!: Pair;
  private re!: Bytes;
  private receiveKey!: Bytes;
  private sendKey!: Bytes;
  private got = 0;
  private sent = 0;
  private line = "";
  private queue: Promise<void> = Promise.resolve();

  constructor(
    private readonly key: Pair,
    private readonly wire: Wire,
    private readonly o: MacOptions,
  ) {}

  hear(record: Uint8Array): Promise<void> {
    const copy = cat(record);
    return (this.queue = this.queue.then(() => this.take(copy)));
  }

  private mix(data: Uint8Array) {
    this.h = hash(this.h, data);
  }
  private async agreed(secret: Promise<Bytes>) {
    [this.ck, this.k] = hkdf(this.ck, await secret);
    this.n = 0;
  }
  private put(plain: Uint8Array): Bytes {
    const sealed = this.k ? seal(this.k, this.n++, this.h, plain) : cat(plain);
    this.mix(sealed);
    return sealed;
  }
  private read(sealed: Uint8Array): Bytes {
    const plain = open(this.k!, this.n++, this.h, sealed);
    this.mix(sealed);
    return plain;
  }

  private async take(record: Bytes) {
    switch (this.step++) {
      case 0:
        return this.mix(record); // the prelude is the prologue
      case 1: {
        this.re = record.slice(0, 32);
        this.mix(this.re);
        this.mix(record.subarray(32));
        this.e = await pair();
        this.mix(this.e.raw);
        await this.agreed(dh(this.e, this.re));
        const s = this.put(this.key.raw);
        await this.agreed(dh(this.key, this.re));
        return this.wire.say(cat(this.e.raw, s, this.put(new Uint8Array())));
      }
      case 2: {
        const rs = this.read(record.subarray(0, 48));
        await this.agreed(dh(this.e, rs));
        this.hello = text(this.read(record.subarray(48)));
        [this.receiveKey, this.sendKey] = hkdf(this.ck, new Uint8Array());
        this.browser = Buffer.from(rs).toString("base64");
        if (this.o.admits(this.browser)) return this.record('{"accepted":true}');
        this.record('{"accepted":false,"error":"this is not one of this person\'s machines"}');
        return this.wire.close(1000);
      }
      case 3: {
        const asked = this.unseal(record);
        if (asked !== '\0cmux-circuit/1\n{"service":"cmux-tui","target":"session"}') throw new Error(`an unknown service hello: ${asked}`);
        return this.record(this.o.service ?? '{"ok":true}');
      }
      default: {
        this.line += this.unseal(record);
        const lines = this.line.split("\n");
        this.line = lines.pop()!;
        for (const l of lines) this.o.command(JSON.parse(l) as Record<string, unknown>, this);
      }
    }
  }
  private unseal(record: Bytes): string {
    if (Number(new DataView(record.buffer).getBigUint64(0)) !== this.got) throw new Error("a record is missing");
    return text(open(this.receiveKey, this.got++, new Uint8Array(), record.subarray(8)));
  }
  private record(s: string) {
    const n = new Uint8Array(8);
    new DataView(n.buffer).setBigUint64(0, BigInt(this.sent));
    this.wire.say(cat(n, seal(this.sendKey, this.sent++, new Uint8Array(), bytes(s))));
  }
  /** A line of the session, cut where a record can be cut. */
  say(m: unknown) {
    const line = `${JSON.stringify(m)}\n`;
    this.record(line.slice(0, 7));
    this.record(line.slice(7));
  }
}
