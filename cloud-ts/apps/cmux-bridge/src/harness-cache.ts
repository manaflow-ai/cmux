import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import type { HarnessInfo } from "@cloud-ts/protocol";

// What the machines report about each harness (`GET /v1/harnesses`: installed, its models, efforts and modes),
// kept beside the chat map for a few minutes. cmux starts one bridge per chat, so without this every new chat
// waited for the sign-in and that list before its pickers could be drawn, and its first prompt waited behind them.
// The list names models and settings only: no account, no token, nothing of a chat. It is kept per control plane,
// build space and team, and a chat that opens on a kept list asks for a fresh one at once.

/** How long a kept list opens a chat's pickers; the fresh one replaces it as soon as it is read. */
export const HARNESSES_KEPT_MS = 5 * 60_000;

type Kept = Record<string, { at: number; list: HarnessInfo[] }>;

function readAll(file: string): Kept {
  try {
    if (existsSync(file)) {
      const v: unknown = JSON.parse(readFileSync(file, "utf8"));
      if (v && typeof v === "object" && !Array.isArray(v)) return v as Kept;
    }
  } catch {}
  return {};
}

/** The list kept for `key`, when it is younger than `HARNESSES_KEPT_MS`. */
export function keptHarnesses(file: string, key: string, now = Date.now()): HarnessInfo[] | undefined {
  const k = readAll(file)[key];
  return k && Array.isArray(k.list) && typeof k.at === "number" && now - k.at >= 0 && now - k.at < HARNESSES_KEPT_MS ? k.list : undefined;
}

/** Keeps `list` for `key`, and drops what has aged out. Never throws: a list not kept is read again. */
export function keepHarnesses(file: string, key: string, list: HarnessInfo[], now = Date.now()): void {
  try {
    const all = Object.fromEntries(Object.entries(readAll(file)).filter(([, v]) => now - v.at < HARNESSES_KEPT_MS));
    all[key] = { at: now, list };
    mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
    const tmp = `${file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(all), { mode: 0o600 });
    renameSync(tmp, file);
  } catch {}
}
