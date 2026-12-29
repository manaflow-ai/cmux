// Tunables: named values a component reads at run time that a person can edit in the gallery,
// for choices an arm list cannot hold (a curve, a length). Experiments (experiment.ts) compare a
// few fixed implementations; a tunable is one implementation with an open value.
//
// A tunable is defined in code next to the component it tunes, with the value that ships. The
// component asks `tunableValue(tunable)` for the value to use. A good value ships by changing
// `defaultValue` in the definition.
//
// The value comes from one place, in this order:
//   1. an override the host installs before the page loads (`globalThis.cmuxTunables`: the
//      gallery's stage frame sets it from its `tune` query key);
//   2. the debug key `cmux.tunables` in localStorage, a JSON object `{ "<id>": "<value>" }`
//      (for dogfood in the app: set it in the web inspector and reload the pane);
//   3. the tunable's `defaultValue`.
// An invalid value anywhere falls through to the next source, so a stale key never breaks a page.
import { formatBezier, parseBezier, type CubicBezier } from "../ui/cubicBezier";
import { EXPERIMENT_ID } from "./experiment";

export type BezierTunable = {
  /** Lower kebab case, unique: `diff-tree-marquee-easing`. */
  id: string;
  title: string;
  /** One or two sentences: what the value changes and what to look for. */
  description: string;
  kind: "cubic-bezier";
  /** The value that ships. */
  defaultValue: CubicBezier;
  /** Named starting points for the editor, besides the CSS keywords. */
  presets?: Record<string, CubicBezier>;
};

export type Tunable = BezierTunable;

export function defineTunable(tunable: Tunable): Tunable {
  return tunable;
}

/** The localStorage debug key. */
export const TUNABLES_STORAGE_KEY = "cmux.tunables";

export type TunableOverrides = Record<string, string>;

declare global {
  // eslint-disable-next-line no-var -- a host-installed global, read once per lookup.
  var cmuxTunables: TunableOverrides | undefined;
}

const EMPTY_OVERRIDES: Readonly<TunableOverrides> = Object.freeze({});

// The debug key's parse, kept against its raw text: a lookup on a render path reads the key on
// every call, and parsing it each time cost a chat switch milliseconds. A changed value re-parses.
let stored: { text: string | null | undefined; overrides: Readonly<TunableOverrides> } | undefined;

function storedOverrides(): Readonly<TunableOverrides> {
  let text: string | null | undefined;
  try {
    text = globalThis.localStorage?.getItem(TUNABLES_STORAGE_KEY);
  } catch {
    // No storage (a sandboxed page): no override.
    return EMPTY_OVERRIDES;
  }
  if (stored !== undefined && stored.text === text) return stored.overrides;
  let overrides: Readonly<TunableOverrides> = EMPTY_OVERRIDES;
  if (text) {
    try {
      const parsed: unknown = JSON.parse(text);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        overrides = Object.freeze(parsed as TunableOverrides);
      }
    } catch {
      // A malformed value: no override.
    }
  }
  stored = { text, overrides };
  return overrides;
}

const parse = (value: unknown) => (typeof value === "string" ? parseBezier(value) : undefined);

function ownOverride(map: Readonly<TunableOverrides> | undefined, id: string): unknown {
  return map && Object.prototype.hasOwnProperty.call(map, id) ? map[id] : undefined;
}

/** The value to use: the host override, else the debug key, else the default. */
export function tunableValue(
  tunable: Tunable,
  sources?: { overrides?: TunableOverrides; stored?: TunableOverrides },
): CubicBezier {
  const overrides = sources?.overrides ?? globalThis.cmuxTunables;
  const fromHost = parse(ownOverride(overrides, tunable.id));
  if (fromHost) return fromHost;
  const storedMap = sources?.stored ?? storedOverrides();
  return parse(ownOverride(storedMap, tunable.id)) ?? tunable.defaultValue;
}

/** The gallery's `tune` query value: `<id>=<value>` pairs split by `;`. Invalid pairs are dropped. */
export function readTunes(text: string): TunableOverrides {
  const tunes: TunableOverrides = {};
  if (!text) return tunes;
  let start = 0;
  while (start <= text.length) {
    const semi = text.indexOf(";", start);
    const end = semi < 0 ? text.length : semi;
    const at = text.indexOf("=", start);
    if (at > start && at < end) {
      const id = text.slice(start, at);
      if (id !== "__proto__" && EXPERIMENT_ID.test(id)) {
        const value = parseBezier(text.slice(at + 1, end));
        if (value) tunes[id] = formatBezier(value);
      }
    }
    if (semi < 0) break;
    start = semi + 1;
  }
  return tunes;
}

export function writeTunes(tunes: TunableOverrides): string {
  const keys = Object.keys(tunes).sort();
  if (keys.length === 0) return "";
  const parts: string[] = [];
  for (let i = 0; i < keys.length; i += 1) {
    const id = keys[i]!;
    parts.push(`${id}=${tunes[id]}`);
  }
  return parts.join(";");
}

/** Definition problems: ids, defaults the parser accepts, no repeats. */
export function validateTunables(tunables: readonly Tunable[]): string[] {
  const problems: string[] = [];
  const seen = new Set<string>();
  for (const tunable of tunables) {
    if (!EXPERIMENT_ID.test(tunable.id)) problems.push(`${tunable.id}: the id must be lower kebab case`);
    if (seen.has(tunable.id)) problems.push(`${tunable.id}: duplicate tunable id`);
    seen.add(tunable.id);
    if (!parseBezier(formatBezier(tunable.defaultValue)))
      problems.push(`${tunable.id}: the default is not a valid curve`);
    const presets = tunable.presets;
    if (presets) {
      for (const name in presets) {
        if (!Object.prototype.hasOwnProperty.call(presets, name)) continue;
        if (!parseBezier(formatBezier(presets[name]!)))
          problems.push(`${tunable.id}: preset ${name} is not a valid curve`);
      }
    }
  }
  return problems;
}
