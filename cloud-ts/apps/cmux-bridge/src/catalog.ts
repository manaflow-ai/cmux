import { readFileSync, realpathSync } from "node:fs";
import { isAbsolute, join, relative, resolve } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import type { EnvironmentCreateRequest, EnvironmentInfo, EnvironmentUpdateRequest } from "@cloud-ts/protocol/ext/env";
import type { SnapshotInfo } from "@cloud-ts/protocol/ext/lifecycle";

// The composer's Cloud options beyond one chat: the account's environments and snapshots, for cmux's menus and its
// Cloud Environment editor, in the shapes those already read (cmux's `cloud.environment.*` and
// `cloud.snapshot.list` replies). The page asks through one option of a chat, `cloud_catalog`:
//
//   list                         environments and snapshots (also told unasked to a chat in no folder)
//   get:<id>                     one environment
//   update:<JSON {id, patch}>    the editor's Save: name, setup_script, env_vars
//   create:<JSON {name, repo?}>  a new environment; Cloud v2 builds one from a repository, so `repo` is needed
//   derive:<JSON {repo, ref?}>   the environment of a repository, made if there is none
//   delete:<id>
//
// and the variables a start takes from this computer by reference, `cloud_env_refs` (`resolveRefs`).

/** cmux's Cloud environment, as its editor reads one (webviews pages/cloud/environmentModel.ts `CloudEnvironment`). */
export type CatalogEnvironment = {
  id: string;
  scope: "personal" | "team";
  name: string;
  is_default: boolean;
  setup_script: string | null;
  /** Names with empty values: Cloud v2 never returns a stored value. An empty value in a patch keeps what is stored. */
  env_vars: { name: string; value: string }[];
  secrets: never[];
  network: { mode: "full"; package_managers: boolean; domains: string[] };
  created_at: string;
  updated_at: string;
  updated_by: string;
  secret_routes: false;
  /** Cloud v2's own: the repository the environment is built from and where its build stands. */
  repo?: string;
  status?: string;
};
export type CatalogSnapshot = { id: string; name: string; created_at: string; size?: string };
export type Catalog = { environments: CatalogEnvironment[]; snapshots: CatalogSnapshot[]; error?: string };
/** What one ask answers: the lists, or the one environment it read, wrote or made. */
export type CatalogAnswer = Partial<Catalog> & { environment?: CatalogEnvironment; deleted?: string };

const iso = (ms: number) => new Date(ms).toISOString();

export function catalogEnvironment(e: EnvironmentInfo): CatalogEnvironment {
  return {
    id: e.id,
    scope: e.teamId ? "team" : "personal",
    name: e.name,
    is_default: false,
    setup_script: e.setup || null,
    env_vars: e.envKeys.map((name) => ({ name, value: "" })),
    secrets: [],
    network: { mode: "full", package_managers: true, domains: [] },
    created_at: iso(e.createdAt),
    updated_at: iso(e.updatedAt),
    updated_by: e.createdBy ?? "",
    secret_routes: false,
    ...(e.repo.owner && e.repo.name ? { repo: `${e.repo.owner}/${e.repo.name}` } : {}),
    status: e.status,
  };
}

export function catalogSnapshot(s: SnapshotInfo): CatalogSnapshot {
  return { id: s.id, name: s.name, created_at: iso(s.createdAt), size: s.size };
}

/** Both lists. One that cannot be read is empty and `error` says why; the other is still answered. */
export async function readCatalog(client: CloudClient): Promise<Catalog> {
  const errors: string[] = [];
  const [environments, snapshots] = await Promise.all([
    client.call<{ environments: EnvironmentInfo[] }>("GET", "/v1/environments").then(
      (r) => r.environments.map(catalogEnvironment),
      (e) => (errors.push((e as Error).message), []),
    ),
    client.call<{ snapshots: SnapshotInfo[] }>("GET", "/v1/snapshots").then(
      (r) => r.snapshots.map(catalogSnapshot),
      (e) => (errors.push((e as Error).message), []),
    ),
  ]);
  return { environments, snapshots, ...(errors.length ? { error: errors.join("; ") } : {}) };
}

type Patch = { name?: unknown; setup_script?: unknown; env_vars?: unknown; set_secrets?: unknown; remove_secrets?: unknown };

/** cmux's editor patch as Cloud v2's update. Secrets have no Cloud v2 counterpart (no vault at the edge): refused, never stored as variables. */
export function updateRequest(patch: Patch, stored: EnvironmentInfo): EnvironmentUpdateRequest {
  if ((Array.isArray(patch.set_secrets) && patch.set_secrets.length) || (Array.isArray(patch.remove_secrets) && patch.remove_secrets.length))
    throw new Error("Cloud v2 environments keep no secrets yet: add the value as a variable, or leave it out");
  const out: EnvironmentUpdateRequest = {};
  if (typeof patch.name === "string" && patch.name.trim()) out.name = patch.name.trim();
  if (typeof patch.setup_script === "string" || patch.setup_script === null) out.setup = patch.setup_script ?? "";
  if (Array.isArray(patch.env_vars)) {
    const rows = patch.env_vars.filter((v): v is { name: string; value: string } => !!v && typeof v.name === "string" && typeof v.value === "string");
    const kept = new Set(stored.envKeys);
    const named = new Set(rows.map((v) => v.name));
    // The editor shows stored names with empty values; Cloud v2 replaces the whole set, so a kept name with no new
    // value, or a name removed, cannot be written without the values this bridge never has.
    const blank = rows.filter((v) => !v.value && kept.has(v.name)).map((v) => v.name);
    const removed = [...kept].filter((name) => !named.has(name));
    if (blank.length || removed.length) {
      const changed = rows.some((v) => v.value) || removed.length > 0;
      if (changed) throw new Error(`Cloud v2 replaces an environment's variables together: give a value for each of ${[...blank, ...removed].join(", ")}, or change none`);
    } else out.env = Object.fromEntries(rows.map((v) => [v.name, v.value]));
  }
  return out;
}

const repoOf = (value: unknown, ref?: unknown) => {
  const m = typeof value === "string" ? /^(?:github:|https:\/\/github\.com\/)?([\w.-]+)\/([\w.-]+?)(?:\.git)?$/.exec(value.trim()) : null;
  if (!m) return undefined;
  return { owner: m[1]!, name: m[2]!, ...(typeof ref === "string" && ref ? { ref } : {}) };
};

const parse = (json: string, verb: string): Record<string, unknown> => {
  try {
    const v = JSON.parse(json) as unknown;
    if (v && typeof v === "object" && !Array.isArray(v)) return v as Record<string, unknown>;
  } catch {
    // Falls through.
  }
  throw new Error(`cloud_catalog ${verb} takes a JSON object`);
};

/** One `cloud_catalog` ask. */
export async function catalogAsk(client: CloudClient, value: string): Promise<CatalogAnswer> {
  const at = value.indexOf(":");
  const verb = at < 0 ? value : value.slice(0, at);
  const rest = at < 0 ? "" : value.slice(at + 1);
  const one = (id: string) => client.call<{ environment: EnvironmentInfo }>("GET", `/v1/environments/${encodeURIComponent(id)}`).then((r) => r.environment);
  switch (verb) {
    case "list":
      return readCatalog(client);
    case "get":
      return { environment: catalogEnvironment(await one(rest)) };
    case "update": {
      const p = parse(rest, verb);
      if (typeof p.id !== "string" || !p.id) throw new Error("cloud_catalog update names the environment's id");
      const body = updateRequest((p.patch ?? {}) as Patch, await one(p.id));
      const r = await client.call<{ environment: EnvironmentInfo }>("PATCH", `/v1/environments/${encodeURIComponent(p.id)}`, body);
      return { environment: catalogEnvironment(r.environment) };
    }
    case "create":
    case "derive": {
      const p = parse(rest, verb);
      const repo = repoOf(p.repo, p.ref);
      if (!repo) throw new Error("A Cloud v2 environment is built from a GitHub repository: pick the repository first");
      if (verb === "derive") {
        const all = await client.call<{ environments: EnvironmentInfo[] }>("GET", "/v1/environments");
        const found = all.environments.find((e) => e.repo.owner?.toLowerCase() === repo.owner.toLowerCase() && e.repo.name?.toLowerCase() === repo.name.toLowerCase());
        if (found) return { environment: catalogEnvironment(found) };
      }
      const body: EnvironmentCreateRequest = { name: typeof p.name === "string" && p.name.trim() ? p.name.trim() : `${repo.owner}/${repo.name}`, repo };
      const r = await client.call<{ environment: EnvironmentInfo }>("POST", "/v1/environments", body);
      return { environment: catalogEnvironment(r.environment) };
    }
    case "delete":
      await client.call("DELETE", `/v1/environments/${encodeURIComponent(rest)}`);
      return { deleted: rest };
  }
  throw new Error(`cloud_catalog takes list, get, update, create, derive or delete, not ${verb.slice(0, 40)}`);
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
  const v = parse(json, "refs");
  const out: Record<string, string> = {};
  for (const [k, x] of Object.entries(v)) if (/^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(k) && typeof x === "string") out[k] = x;
  return out;
}

/**
 * The values of a start's variables given by reference, read on this computer when the chat starts:
 * `folder:<file>#<NAME>` is NAME in that env file of the chat's folder (never a file outside it). `values` go to the
 * machine as the chat's variables. A credential-shaped name is withheld: cmux's Cloud sends such a value only to
 * the hosts it is for and never puts it on the machine, and Cloud v2 has no such path yet. `skipped` says each
 * name left out and why, with no value in it.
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
      skipped.push({ name, why: "a secret: Cloud v2 has no vault to send it through" });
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
