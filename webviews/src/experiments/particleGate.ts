// Particle's release gate (`particleInferenceRelease`, releaseFlags.ts) for rows that run Particle's inference:
// an acpmux harness (`_acpmux/harnesses`) or a Settings > Models connection (`_mux/connections`). acpmux marks
// each such row `particle: true` (`byo_endpoint::is_particle`: a profile named for Particle, an endpoint at
// Particle's API, or Particle's models); a row from an older daemon or another machine that says nothing is
// still Particle when its id, family or provider is (`particle`, `particle-2`) or its endpoint is Particle's host.
//
// Every surface that lists harnesses or connections reads its rows through ``particleHidden``: Settings > Models
// (Your connections, Cloud models), the composer's and a machine's agents and the Chief's Harness menu
// (`isPickerHarness`), and Settings > Agents. #79237 gated included inference and the cmux models preset only,
// so a Particle endpoint the person had added stayed in Your connections (cmux issue
// https://github.com/manaflow-ai/cmux/issues/82812). particleGate.test.ts walks every one of these surfaces.
import { releaseFlagOn } from "./releaseFlags";

/// A harness or connection row as the gate reads it; every field is optional (rows differ by surface and daemon).
export type ParticleRow = {
  id?: unknown;
  particle?: unknown;
  family?: unknown;
  families?: unknown;
  provider?: unknown;
  endpoint?: unknown;
};

const PARTICLE_HOST = "particle.ai";
const PARTICLE_HOST_SUFFIX = ".particle.ai";
const PARTICLE_NAME_RE = /^particle(?:$|-)/;
// Punycode-safe fast path for clean ASCII http(s) hostnames without allocating `new URL()`.
const FAST_PARTICLE_URL_RE =
  /^https?:\/\/((?:(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*))(?::(\d{1,5}))?(?:[/?#]|$)/i;

const named = (value: unknown): boolean =>
  typeof value === "string" && PARTICLE_NAME_RE.test(value.trim().toLowerCase());

function particleHost(endpoint: unknown): boolean {
  const baseUrl = endpoint && typeof endpoint === "object" ? (endpoint as { baseUrl?: unknown }).baseUrl : undefined;
  if (typeof baseUrl !== "string") return false;
  const trimmed = baseUrl.trim();
  const fast = FAST_PARTICLE_URL_RE.exec(trimmed);
  if (fast && (fast[2] === undefined || Number(fast[2]) <= 65_535)) {
    const host = fast[1]!.toLowerCase();
    return host === PARTICLE_HOST || host.endsWith(PARTICLE_HOST_SUFFIX);
  }
  try {
    const host = new URL(trimmed).hostname.toLowerCase();
    return host === PARTICLE_HOST || host.endsWith(PARTICLE_HOST_SUFFIX);
  } catch {
    return false;
  }
}

/// Whether `row` runs Particle's inference: the daemon's mark, else its id, family, provider or endpoint host.
export function isParticle(row: ParticleRow, id?: string): boolean {
  if (row.particle === true) return true;
  if (named(id) || named(row.id) || named(row.family) || named(row.provider)) return true;
  if (Array.isArray(row.families)) {
    for (let i = 0; i < row.families.length; i += 1) {
      if (named(row.families[i])) return true;
    }
  }
  return particleHost(row.endpoint);
}

/// Whether `row` is left out now: it is Particle's and Particle's release gate is closed.
export function particleHidden(row: ParticleRow, id?: string): boolean {
  return !releaseFlagOn("particleInferenceRelease") && isParticle(row, id);
}
