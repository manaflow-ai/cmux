import { EXIT, OpError } from "../../../packages/client/src/ops.ts";

// Hand-rolled argument parsing: no dependency, nothing to load at startup.

/** A flag takes a value ("s"), may repeat ("m": values joined by MULTI_SEP), is a switch ("b"), or is another flag's alias ("=name"). */
export type FlagSpec = Record<string, "s" | "m" | "b" | `=${string}`>;
export const MULTI_SEP = "\u0000";
export type Parsed = {
  flags: Record<string, string | boolean>;
  pos: string[];
  /** Everything after a bare `--`, or null when there was none. */
  rest: string[] | null;
};

export const GLOBAL_FLAGS: FlagSpec = {
  json: "b",
  url: "s",
  token: "s",
  "token-file": "s",
  help: "b",
  h: "=help",
  quiet: "b",
  q: "=quiet",
};

export const usage = (message: string) => new OpError("usage", message, EXIT.usage);

export function parseArgs(argv: string[], spec: FlagSpec): Parsed {
  const all: FlagSpec = { ...GLOBAL_FLAGS, ...spec };
  const out: Parsed = { flags: {}, pos: [], rest: null };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]!;
    if (a === "--") {
      out.rest = argv.slice(i + 1);
      break;
    }
    if (a === "-" || !a.startsWith("-")) {
      out.pos.push(a);
      continue;
    }
    const eq = a.startsWith("--") ? a.indexOf("=") : -1;
    let name = a.replace(/^--?/, "");
    let value: string | undefined;
    if (eq > 0) {
      name = a.slice(2, eq);
      value = a.slice(eq + 1);
    }
    let kind = all[name];
    if (kind?.startsWith("=")) {
      name = kind.slice(1);
      kind = all[name];
    }
    if (!kind) throw usage(`unknown flag ${a.split("=")[0]}`);
    if (kind === "b") {
      if (value !== undefined && value !== "true" && value !== "false") throw usage(`--${name} takes no value`);
      out.flags[name] = value !== "false";
      continue;
    }
    if (value === undefined) {
      value = argv[++i];
      if (value === undefined) throw usage(`--${name} needs a value`);
    }
    const prev = out.flags[name];
    out.flags[name] = kind === "m" && typeof prev === "string" ? `${prev}${MULTI_SEP}${value}` : value;
  }
  return out;
}

/** "30s", "5m", "1h", "1d", or a bare number of seconds, as seconds. */
export function seconds(s: string, what = "--timeout"): number {
  const m = /^(\d+(?:\.\d+)?)(ms|s|m|h|d)?$/.exec(s.trim());
  if (!m) throw usage(`${what} takes a duration such as 30s, 5m or 1h, not ${s}`);
  const n = Number(m[1]);
  return n * { ms: 0.001, s: 1, m: 60, h: 3600, d: 86400 }[m[2] ?? "s"]!;
}

export function integer(s: string, what: string): number {
  if (!/^\d+$/.test(s)) throw usage(`${what} takes a whole number, not ${s}`);
  return Number(s);
}
