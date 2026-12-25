// l10n-allow-file: reusable differential correctness and worst-case perf verification harness.

const MASK_64 = (1n << 64n) - 1n;
const GOLDEN_GAMMA = 0x9e3779b97f4a7c15n;
const DEFAULT_SEED = 0x517cc1b727220a95n;

/**
 * Deterministic 64-bit SplitMix64 PRNG for reproducible fuzzing and differential testing.
 * Seed via `VERIFY_SEED` (decimal or `0x...` hex) to reproduce any failure deterministically.
 */
export class SplitMix64 {
  private state: bigint;
  readonly initialSeed: bigint;

  constructor(seed: bigint | number | string = DEFAULT_SEED) {
    this.initialSeed = normalizeSeed(seed);
    this.state = this.initialSeed;
  }

  nextUint64(): bigint {
    this.state = (this.state + GOLDEN_GAMMA) & MASK_64;
    let z = this.state;
    z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & MASK_64;
    z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & MASK_64;
    return (z ^ (z >> 31n)) & MASK_64;
  }

  nextUint32(): number {
    return Number(this.nextUint64() & 0xffffffffn);
  }

  /** Uniform float in `[0, 1)`. */
  nextFloat(): number {
    return this.nextUint32() / 0x1_0000_0000;
  }

  /** Uniform integer in `[min, max]` (inclusive). */
  int(min: number, max: number): number {
    if (max <= min) return min;
    const span = max - min + 1;
    return min + (this.nextUint32() % span);
  }

  bool(probability = 0.5): boolean {
    return this.nextFloat() < probability;
  }

  pick<T>(items: readonly T[]): T {
    if (items.length === 0) throw new Error("SplitMix64.pick called on empty array");
    return items[this.nextUint32() % items.length]!;
  }

  shuffle<T>(items: readonly T[]): T[] {
    const copy = items.slice();
    for (let i = copy.length - 1; i > 0; i -= 1) {
      const j = this.nextUint32() % (i + 1);
      const tmp = copy[i]!;
      copy[i] = copy[j]!;
      copy[j] = tmp;
    }
    return copy;
  }

  string(alphabet: string, minLen: number, maxLen: number): string {
    const len = this.int(minLen, maxLen);
    let out = "";
    for (let i = 0; i < len; i += 1) {
      out += alphabet[this.nextUint32() % alphabet.length]!;
    }
    return out;
  }
}

export function normalizeSeed(seed: bigint | number | string): bigint {
  if (typeof seed === "bigint") return seed & MASK_64;
  if (typeof seed === "number") return BigInt(Math.trunc(seed)) & MASK_64;
  const trimmed = seed.trim();
  if (!trimmed) return DEFAULT_SEED;
  if (/^0x[0-9a-f]+$/i.test(trimmed) || /^-?\d+$/.test(trimmed)) {
    return BigInt(trimmed) & MASK_64;
  }
  // FNV-1a 64-bit hash for arbitrary string seeds.
  let h = 0xcbf29ce484222325n;
  for (let i = 0; i < trimmed.length; i += 1) {
    h ^= BigInt(trimmed.charCodeAt(i));
    h = (h * 0x100000001b3n) & MASK_64;
  }
  return h & MASK_64;
}

export function resolveVerifySeed(fallback: bigint | number | string = DEFAULT_SEED): bigint {
  const envSeed = typeof process !== "undefined" ? process.env?.VERIFY_SEED : undefined;
  return envSeed !== undefined && envSeed.trim() !== "" ? normalizeSeed(envSeed) : normalizeSeed(fallback);
}

export function formatSeed(seed: bigint): string {
  return `0x${(seed & MASK_64).toString(16)}`;
}

export type AdversarialCase<Input> = {
  label: string;
  input: Input;
  /** Optional per-case maximum slowdown vs reference (`candidateMs / max(referenceMs, 0.2)`). */
  maxSlowdown?: number;
  /** Optional per-case hard wall-clock ceiling in milliseconds for `candidate`. */
  maxMs?: number;
};

export type ScalingProbe<Input> = {
  label: string;
  small: Input;
  large: Input;
  /** Maximum allowed `largeMs / max(smallMs, 0.05)` ratio (e.g. catches quadratic blowups). */
  maxScalingRatio: number;
  /** Optional hard wall-clock ceiling for `large` in milliseconds. */
  maxLargeMs?: number;
};

export type EqualityContext<Input> = {
  name: string;
  seed: string;
  kind: "random" | "adversarial" | "scaling";
  index: number;
  label?: string;
  input: Input;
};

export type DifferentialVerifySpec<Input, Output> = {
  name: string;
  seed?: bigint | number | string;
  reference: (input: Input) => Output;
  candidate: (input: Input) => Output;
  cases: readonly Input[] | ((rng: SplitMix64) => readonly Input[]);
  adversarialCases?: readonly AdversarialCase<Input>[] | ((rng: SplitMix64) => readonly AdversarialCase<Input>[]);
  scalingProbe?: ScalingProbe<Input> | ((rng: SplitMix64) => ScalingProbe<Input>);
  /** Maximum allowed `candidateMs / max(referenceMs, 0.2)` across adversarial cases (default 6). */
  maxWorstCaseSlowdown?: number;
  /** Optional hard wall-clock ceiling per adversarial case (ms). */
  maxAdversarialMs?: number;
  /** Median trials for timing adversarial/scaling probes (default 3). */
  benchTrials?: number;
  /** Custom equality assertion; defaults to strict deep structural equality. */
  assertEqual?: (actual: Output, expected: Output, context: EqualityContext<Input>) => void;
  /** Optional bounded-memory / cache-cap invariant check invoked after all cases complete. */
  memoryInvariant?: () => void;
};

export type AdversarialTiming = {
  label: string;
  candidateMs: number;
  referenceMs: number;
  slowdown: number;
};

export type DifferentialVerifyReport = {
  name: string;
  seed: string;
  randomPassed: number;
  adversarialPassed: number;
  adversarialTimings: AdversarialTiming[];
  maxObservedSlowdown: number;
  scaling?: {
    label: string;
    smallMs: number;
    largeMs: number;
    ratio: number;
  };
};

function findMismatch(actual: unknown, expected: unknown, path = "$"): string | null {
  if (Object.is(actual, expected)) return null;
  if (typeof actual === "number" && typeof expected === "number") {
    if (actual === 0 && expected === 0) return null;
    if (Number.isNaN(actual) && Number.isNaN(expected)) return null;
    return `${path}: expected ${expected}, got ${actual}`;
  }
  if (actual === null || expected === null || typeof actual !== "object" || typeof expected !== "object") {
    return `${path}: expected ${String(expected)}, got ${String(actual)}`;
  }
  if (ArrayBuffer.isView(actual) && ArrayBuffer.isView(expected)) {
    const a = actual as unknown as ArrayLike<number>;
    const b = expected as unknown as ArrayLike<number>;
    if (actual.constructor !== expected.constructor) {
      return `${path}: expected ${expected.constructor.name}, got ${actual.constructor.name}`;
    }
    if (a.length !== b.length) return `${path}.length: expected ${b.length}, got ${a.length}`;
    for (let i = 0; i < a.length; i += 1) {
      const m = findMismatch(a[i], b[i], `${path}[${i}]`);
      if (m) return m;
    }
    return null;
  }
  if (Array.isArray(actual) || Array.isArray(expected)) {
    if (!Array.isArray(actual) || !Array.isArray(expected)) {
      return `${path}: array mismatch`;
    }
    if (actual.length !== expected.length) {
      return `${path}.length: expected ${expected.length}, got ${actual.length}`;
    }
    for (let i = 0; i < actual.length; i += 1) {
      const m = findMismatch(actual[i], expected[i], `${path}[${i}]`);
      if (m) return m;
    }
    return null;
  }
  if (actual instanceof Map || expected instanceof Map) {
    if (!(actual instanceof Map) || !(expected instanceof Map)) return `${path}: Map mismatch`;
    if (actual.size !== expected.size) return `${path}.size: expected ${expected.size}, got ${actual.size}`;
    for (const [k, v] of expected) {
      if (!actual.has(k)) return `${path}.get(${String(k)}): missing key`;
      const m = findMismatch(actual.get(k), v, `${path}.get(${String(k)})`);
      if (m) return m;
    }
    return null;
  }
  if (actual instanceof Set || expected instanceof Set) {
    if (!(actual instanceof Set) || !(expected instanceof Set)) return `${path}: Set mismatch`;
    if (actual.size !== expected.size) return `${path}.size: expected ${expected.size}, got ${actual.size}`;
    for (const v of expected) {
      if (!actual.has(v)) return `${path}: missing Set element ${String(v)}`;
    }
    return null;
  }
  const aObj = actual as Record<string, unknown>;
  const bObj = expected as Record<string, unknown>;
  const aKeys = Object.keys(aObj).filter((k) => aObj[k] !== undefined);
  const bKeys = Object.keys(bObj).filter((k) => bObj[k] !== undefined);
  if (aKeys.length !== bKeys.length) {
    return `${path}: keys mismatch (expected [${bKeys.join(",")}], got [${aKeys.join(",")}])`;
  }
  for (const key of bKeys) {
    if (!(key in aObj)) return `${path}.${key}: missing property`;
    const m = findMismatch(aObj[key], bObj[key], `${path}.${key}`);
    if (m) return m;
  }
  return null;
}

function medianMs(fn: () => void, trials: number): number {
  // Single warmup call to avoid cold-JIT distortion.
  fn();
  const samples: number[] = [];
  for (let i = 0; i < trials; i += 1) {
    const start = performance.now();
    fn();
    samples.push(performance.now() - start);
  }
  samples.sort((a, b) => a - b);
  return samples[Math.floor(samples.length / 2)]!;
}

/**
 * Runs deterministic differential equivalence + adversarial worst-case performance verification
 * of `candidate` against a pure `reference` oracle.
 */
export function verifyDifferential<Input, Output>(
  spec: DifferentialVerifySpec<Input, Output>,
): DifferentialVerifyReport {
  const seed = resolveVerifySeed(spec.seed);
  const seedHex = formatSeed(seed);
  const rng = new SplitMix64(seed);
  const trials = Math.max(1, spec.benchTrials ?? 3);
  const defaultMaxSlowdown = spec.maxWorstCaseSlowdown ?? 6;

  const checkEqual =
    spec.assertEqual ??
    ((actual: Output, expected: Output, ctx: EqualityContext<Input>) => {
      const mismatch = findMismatch(actual, expected);
      if (mismatch !== null) {
        const tag = ctx.label ? `${ctx.kind}#${ctx.index} (${ctx.label})` : `${ctx.kind}#${ctx.index}`;
        throw new Error(
          `[differentialVerify:${ctx.name}] equivalence mismatch at ${tag} (VERIFY_SEED=${ctx.seed}): ${mismatch}`,
        );
      }
    });

  // 1. Seeded random differential equivalence cases.
  const randomCases = typeof spec.cases === "function" ? spec.cases(rng) : spec.cases;
  for (let i = 0; i < randomCases.length; i += 1) {
    const input = randomCases[i]!;
    const expected = spec.reference(input);
    const actual = spec.candidate(input);
    checkEqual(actual, expected, {
      name: spec.name,
      seed: seedHex,
      kind: "random",
      index: i,
      input,
    });
  }

  // 2. Adversarial cases: equivalence + worst-case perf guard.
  const adversarialCases =
    spec.adversarialCases === undefined
      ? []
      : typeof spec.adversarialCases === "function"
        ? spec.adversarialCases(rng)
        : spec.adversarialCases;

  const adversarialTimings: AdversarialTiming[] = [];
  let maxObservedSlowdown = 0;

  for (let i = 0; i < adversarialCases.length; i += 1) {
    const adv = adversarialCases[i]!;
    const expected = spec.reference(adv.input);
    const actual = spec.candidate(adv.input);
    checkEqual(actual, expected, {
      name: spec.name,
      seed: seedHex,
      kind: "adversarial",
      index: i,
      label: adv.label,
      input: adv.input,
    });

    const referenceMs = medianMs(() => {
      spec.reference(adv.input);
    }, trials);
    const candidateMs = medianMs(() => {
      spec.candidate(adv.input);
    }, trials);
    // Floor denominator at 0.25ms to avoid timer-quantization false positives on sub-millisecond ops.
    const slowdown = candidateMs / Math.max(referenceMs, 0.25);
    maxObservedSlowdown = Math.max(maxObservedSlowdown, slowdown);
    adversarialTimings.push({
      label: adv.label,
      candidateMs: +candidateMs.toFixed(4),
      referenceMs: +referenceMs.toFixed(4),
      slowdown: +slowdown.toFixed(2),
    });

    const maxSlowdown = adv.maxSlowdown ?? defaultMaxSlowdown;
    if (slowdown > maxSlowdown) {
      throw new Error(
        `[differentialVerify:${spec.name}] worst-case slowdown cliff at adversarial#${i} (${adv.label}) ` +
          `(VERIFY_SEED=${seedHex}): candidate=${candidateMs.toFixed(3)}ms vs reference=${referenceMs.toFixed(3)}ms ` +
          `(${slowdown.toFixed(2)}x > ${maxSlowdown}x limit)`,
      );
    }
    const maxMs = adv.maxMs ?? spec.maxAdversarialMs;
    if (maxMs !== undefined && candidateMs > maxMs) {
      throw new Error(
        `[differentialVerify:${spec.name}] adversarial latency ceiling exceeded at adversarial#${i} (${adv.label}) ` +
          `(VERIFY_SEED=${seedHex}): candidate=${candidateMs.toFixed(3)}ms > ${maxMs}ms limit`,
      );
    }
  }

  // 3. Optional asymptotic scaling probe (catches quadratic/super-linear cliffs directly).
  let scaling: DifferentialVerifyReport["scaling"];
  if (spec.scalingProbe !== undefined) {
    const probe = typeof spec.scalingProbe === "function" ? spec.scalingProbe(rng) : spec.scalingProbe;
    checkEqual(spec.candidate(probe.small), spec.reference(probe.small), {
      name: spec.name,
      seed: seedHex,
      kind: "scaling",
      index: 0,
      label: `${probe.label}:small`,
      input: probe.small,
    });
    checkEqual(spec.candidate(probe.large), spec.reference(probe.large), {
      name: spec.name,
      seed: seedHex,
      kind: "scaling",
      index: 1,
      label: `${probe.label}:large`,
      input: probe.large,
    });
    const smallMs = medianMs(() => {
      spec.candidate(probe.small);
    }, trials);
    const largeMs = medianMs(() => {
      spec.candidate(probe.large);
    }, trials);
    const ratio = largeMs / Math.max(smallMs, 0.1);
    scaling = {
      label: probe.label,
      smallMs: +smallMs.toFixed(4),
      largeMs: +largeMs.toFixed(4),
      ratio: +ratio.toFixed(2),
    };
    if (ratio > probe.maxScalingRatio) {
      throw new Error(
        `[differentialVerify:${spec.name}] asymptotic scaling cliff in ${probe.label} (VERIFY_SEED=${seedHex}): ` +
          `small=${smallMs.toFixed(3)}ms, large=${largeMs.toFixed(3)}ms, ratio=${ratio.toFixed(2)}x > ${probe.maxScalingRatio}x`,
      );
    }
    if (probe.maxLargeMs !== undefined && largeMs > probe.maxLargeMs) {
      throw new Error(
        `[differentialVerify:${spec.name}] scaling large-input ceiling exceeded in ${probe.label} (VERIFY_SEED=${seedHex}): ` +
          `large=${largeMs.toFixed(3)}ms > ${probe.maxLargeMs}ms`,
      );
    }
  }

  // 4. Optional bounded memory / cache-cap invariant.
  spec.memoryInvariant?.();

  return {
    name: spec.name,
    seed: seedHex,
    randomPassed: randomCases.length,
    adversarialPassed: adversarialCases.length,
    adversarialTimings,
    maxObservedSlowdown: +maxObservedSlowdown.toFixed(2),
    scaling,
  };
}
