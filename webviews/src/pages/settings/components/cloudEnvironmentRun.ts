import type { CloudEnvironmentRow, CloudEnvironmentsRun, CloudEnvironmentVariable } from "../ops";

/** A built environment's status as its string key (the card's row, Default Image's choices). */
export const STATUS: Record<string, string> = {
  unbuilt: "settingsPage.cloudEnvironments.status.unbuilt",
  building: "settingsPage.cloudEnvironments.status.building",
  ready: "settingsPage.cloudEnvironments.status.ready",
  stale: "settingsPage.cloudEnvironments.status.stale",
  failed: "settingsPage.cloudEnvironments.status.failed",
};

/** What the form holds: the fields of `cloud.environment.set`, trimmed on Save. */
export type EnvironmentDraft = {
  name: string;
  repo: string;
  setup_script: string;
  env: CloudEnvironmentVariable[];
};

export const variableValue = (variable: CloudEnvironmentVariable) =>
  "secret" in variable ? variable.secret : variable.value;

/** Field by field, never by JSON text: the host's `{value, name}` and the form's `{name, value}` are
 * the same variable. */
const sameEnv = (a: CloudEnvironmentVariable[], b: CloudEnvironmentVariable[]) =>
  a.length === b.length &&
  a.every(
    (variable, index) =>
      variable.name === b[index]!.name &&
      "secret" in variable === "secret" in b[index]! &&
      variableValue(variable) === variableValue(b[index]!),
  );

/** An edit's Save names only what changed from `row` (the environment as Edit opened it): a rename
 * alone leaves the built snapshot fresh, and a teammate's newer edit to another field stays. */
export function editRun(row: CloudEnvironmentRow, draft: EnvironmentDraft): CloudEnvironmentsRun {
  const env = draft.env.filter((variable) => variable.name);
  const run: Extract<CloudEnvironmentsRun, { action: "save" }> = { action: "save", id: row.id };
  if (draft.name !== row.name) run.name = draft.name;
  if (draft.repo !== (row.repo ?? "")) run.repo = draft.repo;
  if (draft.setup_script !== row.setup_script) run.setup_script = draft.setup_script;
  if (!sameEnv(env, row.env ?? [])) run.env = env;
  return run;
}
