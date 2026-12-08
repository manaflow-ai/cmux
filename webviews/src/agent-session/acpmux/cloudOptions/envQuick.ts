// Cloud options > Environment variables: a quick look at, and quick setup of, the variables a new Cloud chat's
// machine gets. They are the plain variables of the Cloud environment the chat starts in (its pick, else the
// Default Auto runs in, cloudEnvironmentChoice.ts `autoEnvironment`), the ones Settings > Projects & Setup edits:
// sealed in the account's vault (cmux-platform `env_vars_sealed`) and written to the machine's `machine.env` on
// every start. A paste of `.env` text adds or replaces them; a key-shaped name (`*_API_KEY`, `*_TOKEN`) is never a
// plain variable (the platform refuses it, cmux-platform Secrets.ts `keyShapedName`): it stays out of the save and
// the panel sends the person to Projects & Setup, where it becomes a secret sent only to its hosts.

import type { CloudEnvironment, EnvironmentVariable } from "../../../pages/cloud/environmentModel";
import { KEY_SHAPED, parseDotenv } from "../../../pages/shared/dotenv";
import { AUTO_ENVIRONMENT, autoEnvironment } from "../cloudEnvironmentChoice";

/// The platform's rule for a variable's name (environmentModel.ts `validateEnvironment`).
const NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/// The environment the chat starts in: its own pick when the account still has it, else the Default.
export function quickEnvironment(
  environments: readonly CloudEnvironment[],
  pick: string | undefined,
): CloudEnvironment | undefined {
  if (pick && pick !== AUTO_ENVIRONMENT) {
    const picked = environments.find((environment) => environment.id === pick);
    if (picked) return picked;
  }
  const auto = autoEnvironment(environments);
  return auto ? environments.find((environment) => environment.id === auto.id) : undefined;
}

/// What a paste added: the plain variables it set (in paste order), and the names that cannot be plain variables:
/// key-shaped ones (`secret`) and ones the platform would refuse (`invalid`).
export type QuickPaste = { set: EnvironmentVariable[]; secret: string[]; invalid: string[] };

/// The pairs in pasted text (`.env` lines, or one `KEY=value`), sorted into what the panel can save and what it
/// cannot. Null when the text holds no `KEY=` line.
export function readQuickPaste(text: string): QuickPaste | null {
  const pairs = parseDotenv(text);
  if (!pairs) return null;
  const paste: QuickPaste = { set: [], secret: [], invalid: [] };
  for (const pair of pairs) {
    if (!NAME.test(pair.name)) paste.invalid.push(pair.name);
    else if (KEY_SHAPED.test(pair.name)) paste.secret.push(pair.name);
    else paste.set.push(pair);
  }
  return paste;
}

/// The variables after a paste: a name already there takes the pasted value in place, a new one goes at the end.
export function withPasted(
  variables: readonly EnvironmentVariable[],
  pasted: readonly EnvironmentVariable[],
): EnvironmentVariable[] {
  const next = variables.map((variable) => pasted.find((pair) => pair.name === variable.name) ?? variable);
  for (const pair of pasted) if (!variables.some((variable) => variable.name === pair.name)) next.push(pair);
  return next.map(({ name, value }) => ({ name, value }));
}

/// Whether the draft differs from what the environment has: Save is offered only then.
export function quickChanged(environment: CloudEnvironment, draft: readonly EnvironmentVariable[]): boolean {
  const stored = environment.env_vars.map(({ name, value }) => ({ name, value }));
  return JSON.stringify(stored) !== JSON.stringify(draft.map(({ name, value }) => ({ name, value })));
}

/// Masks a value for the row: the same dots for every value, so its length says nothing about it.
export const MASKED_VALUE = "••••••••";
