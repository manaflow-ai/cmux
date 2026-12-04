import type {
  CloudEnvironmentRow,
  CloudEnvironmentSecretWrite,
  CloudEnvironmentsRun,
  CloudEnvironmentVariable,
} from "../ops";

/** A built environment's status as its string key (the card's row, Default Image's choices). */
export const STATUS: Record<string, string> = {
  unbuilt: "settingsPage.cloudEnvironments.status.unbuilt",
  building: "settingsPage.cloudEnvironments.status.building",
  ready: "settingsPage.cloudEnvironments.status.ready",
  stale: "settingsPage.cloudEnvironments.status.stale",
  failed: "settingsPage.cloudEnvironments.status.failed",
  on_start: "settingsPage.cloudEnvironments.status.onStart",
};

/** A form row: a variable, and on an editor-store secret the value typed to replace the stored one (write-only,
 * never read back). */
export type DraftVariable = CloudEnvironmentVariable & { typed?: string };

/** What the form holds: the fields of `cloud.environment.set`, trimmed on Save. */
export type EnvironmentDraft = {
  name: string;
  repo: string;
  setup_script: string;
  env: DraftVariable[];
};

export const variableValue = (variable: CloudEnvironmentVariable) =>
  "secret" in variable ? variable.secret : variable.value;

/** An environment of `/v1/cloud-environments`, the store the composer's Environment editor writes (`env_` and 24
 * hex, cmux-platform EnvironmentWrites.ts), and every new one (a person's create goes there). CloudDO's own older
 * rows (`env_` and 20) keep their vault item secrets and their snapshot builds. */
export const editorStore = (id: string | undefined) => id === undefined || /^env_[0-9a-f]{24}$/.test(id);

/** An editor-store environment with no repository has nothing to build: its setup runs on each new machine. The
 * host says so (`on_start`); a host from before that still answers `unbuilt` for it. */
export const setsUpOnStart = (row: CloudEnvironmentRow) =>
  row.status === "on_start" || (editorStore(row.id) && !row.repo && row.status === "unbuilt");

/** A name that reads as a credential, as the platform refuses it for a plain variable (cmux-platform Secrets.ts
 * keyShapedName): its value would be on the machine for every agent to read, so it belongs in a secret. */
export const keyShaped = (name: string) =>
  /(^|_)(API_KEY|APIKEY|TOKEN|SECRET|SECRET_KEY|ACCESS_KEY|PRIVATE_KEY|PASSWORD|PASSWD)$/i.test(name);

/** Hosts typed into one field, split on commas and spaces, lowercased, each once. */
export const hostList = (text: string) => [
  ...new Set(
    text
      .split(/[\s,]+/)
      .map((host) => host.trim().toLowerCase())
      .filter(Boolean),
  ),
];

const sameHosts = (a: readonly string[], b: readonly string[]) =>
  a.length === b.length && [...a].sort().every((host, index) => host === [...b].sort()[index]);

/** Field by field, never by JSON text: the host's `{value, name}` and the form's `{name, value}` are
 * the same variable. A secret's hosts and typed value are not compared here: they go in `secrets`. */
const sameEnv = (a: CloudEnvironmentVariable[], b: CloudEnvironmentVariable[]) =>
  a.length === b.length &&
  a.every(
    (variable, index) =>
      variable.name === b[index]!.name &&
      "secret" in variable === "secret" in b[index]! &&
      variableValue(variable) === variableValue(b[index]!),
  );

/** Why an editor-store Save can't go yet, and the variable it is about. */
export type SaveProblem = { problem: "secretValue" | "secretHost" | "keyShaped"; name: string };

/**
 * An editor-store Save's `env` and `secrets`. `env` keeps the plain variables and names each stored secret that stays
 * (one left out is removed); a new secret, a new value or new hosts go in `secrets`, written after the save through
 * the editor's store, so `cloud.environment.set` never carries a secret's value. A new secret needs a value, every
 * secret a host, and a new or changed plain variable with a key's name is a secret's job.
 */
export function editorWrites(
  row: CloudEnvironmentRow | undefined,
  draft: DraftVariable[],
): { env: CloudEnvironmentVariable[]; secrets: CloudEnvironmentSecretWrite[] } | SaveProblem {
  const before = row?.env ?? [];
  const env: CloudEnvironmentVariable[] = [];
  const secrets: CloudEnvironmentSecretWrite[] = [];
  for (const variable of draft.filter((variable) => variable.name)) {
    const { name } = variable;
    if (!("secret" in variable)) {
      const kept = before.some((old) => "value" in old && old.name === name && old.value === variable.value);
      if (keyShaped(name) && !kept) return { problem: "keyShaped", name };
      env.push({ name, value: variable.value });
      continue;
    }
    const stored = before.find(
      (old): old is Extract<CloudEnvironmentVariable, { secret: string }> => "secret" in old && old.name === name,
    );
    const hosts = variable.hosts ?? [];
    // A host from before hosts were listed says none for a stored secret: left as it is unless retyped.
    const hostsKnown = stored?.hosts !== undefined;
    const changed = !stored || Boolean(variable.typed) || (hostsKnown && !sameHosts(hosts, stored.hosts ?? []));
    if (!stored && !variable.typed) return { problem: "secretValue", name };
    if (changed && hosts.length === 0) return { problem: "secretHost", name };
    if (stored) env.push({ name, secret: name });
    if (changed) secrets.push({ name, ...(variable.typed ? { value: variable.typed } : {}), hosts });
  }
  return { env, secrets };
}

/** A new environment's Save: everything the form holds. */
export function addRun(draft: EnvironmentDraft): CloudEnvironmentsRun | SaveProblem {
  const writes = editorWrites(undefined, draft.env);
  if ("problem" in writes) return writes;
  return {
    action: "save",
    name: draft.name,
    repo: draft.repo,
    setup_script: draft.setup_script,
    ...(writes.env.length > 0 ? { env: writes.env } : {}),
    ...(writes.secrets.length > 0 ? { secrets: writes.secrets } : {}),
  };
}

/** An edit's Save names only what changed from `row` (the environment as Edit opened it): a rename
 * alone leaves the built snapshot fresh, and a teammate's newer edit to another field stays. */
export function editRun(row: CloudEnvironmentRow, draft: EnvironmentDraft): CloudEnvironmentsRun | SaveProblem {
  const writes = editorStore(row.id)
    ? editorWrites(row, draft.env)
    : {
        env: draft.env.filter((variable) => variable.name).map(({ typed: _typed, ...variable }) => variable),
        secrets: [],
      };
  if ("problem" in writes) return writes;
  return {
    action: "save",
    id: row.id,
    ...(draft.name !== row.name ? { name: draft.name } : {}),
    ...(draft.repo !== (row.repo ?? "") ? { repo: draft.repo } : {}),
    ...(draft.setup_script !== row.setup_script ? { setup_script: draft.setup_script } : {}),
    ...(sameEnv(writes.env, row.env ?? []) ? {} : { env: writes.env }),
    ...(writes.secrets.length > 0 ? { secrets: writes.secrets } : {}),
  };
}
