import { readFileSync, realpathSync } from "node:fs";
import { isAbsolute, join, relative, resolve } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import type { SnapshotInfo } from "@cloud-ts/protocol/ext/lifecycle";

// The composer's Cloud options that only the bridge can answer for a Cloud v2 chat:
//
//   cloud_catalog list     the account's snapshots, for the Cloud options' snapshot menu, in the shape cmux's
//                          `cloud.snapshot.list` answers (also told unasked to a chat in no folder)
//   cloud_env_refs         the variables a start takes from this computer by reference (`resolveRefs`)
//
// Environments are not here. cmux reads and writes them through its own `cloud.environment.*` calls, one store
// for Settings, the composer's editor and `cmux env`; a start names the picked one (`cloud_environment`, extras.ts)
// and the control plane applies it: its variables, its setup script, its secrets' grants.

export type CatalogSnapshot = { id: string; name: string; created_at: string; size?: string };
/** What one ask answers. `error`: the list could not be read, and why. */
export type CatalogAnswer = { snapshots: CatalogSnapshot[]; error?: string };

export function catalogSnapshot(s: SnapshotInfo): CatalogSnapshot {
  return { id: s.id, name: s.name, created_at: new Date(s.createdAt).toISOString(), size: s.size };
}

/** The snapshots. A list that cannot be read is empty and `error` says why. */
export async function readCatalog(client: CloudClient): Promise<CatalogAnswer> {
  return client.call<{ snapshots: SnapshotInfo[] }>("GET", "/v1/snapshots").then(
    (r) => ({ snapshots: r.snapshots.map(catalogSnapshot) }),
    (e) => ({ snapshots: [], error: (e as Error).message }),
  );
}

/** One `cloud_catalog` ask. */
export async function catalogAsk(client: CloudClient, value: string): Promise<CatalogAnswer> {
  if (value === "list") return readCatalog(client);
  throw new Error(`cloud_catalog takes list, not ${value.slice(0, 40)}`);
}

// ---------- variables by reference ----------

/** cmux's rule for a credential-shaped name (webviews cloudOptions/envVars.ts `isSecretEnvName`). */
const SECRET_NAME = /(^|_)(API_KEY|APIKEY|TOKEN|SECRET|SECRET_KEY|ACCESS_KEY|PRIVATE_KEY|PASSWORD|PASSWD)$/i;
export const isSecretName = (name: string) => SECRET_NAME.test(name.trim());

/** `NAME=value` lines of an env file: `export` and quotes dropped, comments and blank lines skipped. */
export function parseEnvFile(text: string): Map<string, string> {
  const out = new Map<string, string>();
  for (const raw of text.split(/\r?\n/)) {
    const m = /^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/.exec(raw);
    if (!m) continue;
    let v = m[2]!.trim();
    const quoted = /^(["'])(.*)\1$/.exec(v);
    if (quoted) v = quoted[1] === '"' ? quoted[2]!.replace(/\\n/g, "\n").replace(/\\(["\\])/g, "$1") : quoted[2]!;
    else v = v.replace(/\s+#.*$/, "");
    out.set(m[1]!, v);
  }
  return out;
}

/** `cloud_env_refs`: a JSON object of variable names to references (`folder:<file>#<NAME>`). */
export function references(json: string): Record<string, string> {
  let v: unknown;
  try {
    v = JSON.parse(json);
  } catch {
    v = undefined;
  }
  if (!v || typeof v !== "object" || Array.isArray(v)) throw new Error("cloud_env_refs takes a JSON object of variable names to references");
  const out: Record<string, string> = {};
  for (const [k, x] of Object.entries(v)) if (/^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(k) && typeof x === "string") out[k] = x;
  return out;
}

/**
 * The values of a start's variables given by reference, read on this computer when the chat starts:
 * `folder:<file>#<NAME>` is NAME in that env file of the chat's folder (never a file outside it). `values` go to the
 * machine as the chat's variables. A credential-shaped name is withheld: cmux sends such a value only through its
 * vault, to the hosts it is for, and never puts it on the machine; this bridge has no way to put a value in the
 * vault, so the name is left out, not sent as a plain variable. `skipped` says each name left out and why, with
 * no value in it.
 */
export function resolveRefs(cwd: string | undefined, refs: Record<string, string>): { values: Record<string, string>; skipped: { name: string; why: string }[] } {
  const values: Record<string, string> = {};
  const skipped: { name: string; why: string }[] = [];
  const files = new Map<string, Map<string, string> | null>();
  for (const [name, ref] of Object.entries(refs)) {
    const m = /^folder:(.+)#([A-Za-z_][A-Za-z0-9_]*)$/.exec(ref);
    if (!m) {
      skipped.push({ name, why: "not a variable of the chat's folder" });
      continue;
    }
    if (isSecretName(name) || isSecretName(m[2]!)) {
      skipped.push({ name, why: "a secret: it goes through the vault, which this start cannot write" });
      continue;
    }
    if (!cwd) {
      skipped.push({ name, why: "the chat has no folder on this computer" });
      continue;
    }
    const file = m[1]!;
    if (!files.has(file)) files.set(file, readInside(cwd, file));
    const value = files.get(file)?.get(m[2]!);
    if (value === undefined) skipped.push({ name, why: `not set in ${file.slice(0, 80)}` });
    else values[name] = value;
  }
  return { values, skipped };
}

/** The env file `file` of `cwd`, only when it is inside `cwd` once links are followed. */
function readInside(cwd: string, file: string): Map<string, string> | null {
  if (isAbsolute(file)) return null;
  try {
    const root = realpathSync(cwd);
    const path = realpathSync(resolve(join(root, file)));
    const rel = relative(root, path);
    if (!rel || rel.startsWith("..") || isAbsolute(rel)) return null;
    return parseEnvFile(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}
