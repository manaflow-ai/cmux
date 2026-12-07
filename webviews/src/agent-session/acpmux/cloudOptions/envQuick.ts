// Cloud options > Environment variables: Vercel-style KEY/VALUE editor synced to the Cloud environment the chat
// starts in (its explicit pick, else a Cloud environment matching the selected folder/repo, else the Default Auto
// runs in). Pasting a `.env` into any Key input (or multi-line / blank Value input) fills rows immediately; Save
// writes plain variables to `env_vars`, key-shaped credentials to write-only `set_secrets` (with well-known hosts
// pre-filled when host-routed secrets are enabled), and removed secrets to `remove_secrets`.

import {
  secretHosts,
  secretRoutesSupported,
  type CloudEnvironment,
  type EnvironmentPatch,
  type EnvironmentVariable,
  type SecretWrite,
} from "../../../pages/cloud/environmentModel";
import { KEY_SHAPED, mergeDotenv, parseDotenv, type DotenvPair } from "../../../pages/shared/dotenv";
import { AUTO_ENVIRONMENT, autoEnvironment } from "../cloudEnvironmentChoice";

/// The platform's rule for a variable's name (environmentModel.ts `validateEnvironment`).
const NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/// Well-known secret delivery hosts (mirroring AgentPaneCloudFolderEnv.knownHosts) so pasted credentials on
/// host-routed environments save immediately instead of requiring a trip to Settings.
export const KNOWN_SECRET_HOSTS: Readonly<Record<string, string>> = {
  ANTHROPIC_API_KEY: "api.anthropic.com",
  OPENAI_API_KEY: "api.openai.com",
  CODEX_API_KEY: "api.openai.com",
  GITHUB_TOKEN: "api.github.com, github.com, uploads.github.com",
  GH_TOKEN: "api.github.com, github.com, uploads.github.com",
  GITHUB_PAT: "api.github.com, github.com, uploads.github.com",
  OPENROUTER_API_KEY: "openrouter.ai",
  GEMINI_API_KEY: "generativelanguage.googleapis.com",
  GOOGLE_API_KEY: "generativelanguage.googleapis.com",
  GOOGLE_GENERATIVE_AI_API_KEY: "generativelanguage.googleapis.com",
  GROQ_API_KEY: "api.groq.com",
  MISTRAL_API_KEY: "api.mistral.ai",
  XAI_API_KEY: "api.x.ai",
  DEEPSEEK_API_KEY: "api.deepseek.com",
  TOGETHER_API_KEY: "api.together.xyz",
  FIREWORKS_API_KEY: "api.fireworks.ai",
  PERPLEXITY_API_KEY: "api.perplexity.ai",
  CEREBRAS_API_KEY: "api.cerebras.ai",
  HF_TOKEN: "huggingface.co",
  HUGGING_FACE_HUB_TOKEN: "huggingface.co",
  STRIPE_API_KEY: "api.stripe.com",
  STRIPE_SECRET_KEY: "api.stripe.com",
  VERCEL_TOKEN: "api.vercel.com",
  CLOUDFLARE_API_TOKEN: "api.cloudflare.com",
  LINEAR_API_KEY: "api.linear.app",
  SLACK_BOT_TOKEN: "slack.com",
  SLACK_TOKEN: "slack.com",
  NPM_TOKEN: "registry.npmjs.org",
  SENTRY_AUTH_TOKEN: "sentry.io",
};

/// One editable row in the popover's KEY / VALUE table.
export type QuickEnvRow = {
  id: string;
  name: string;
  value: string;
  /** True for secrets already stored write-only on the server (empty value keeps the sealed secret). */
  storedSecret?: boolean;
};

let nextRowSeq = 0;
export const quickRowId = () => `envq-${++nextRowSeq}`;
export const BLANK_ROW_ID = "envq-blank";

/// The selected folder's base name (`/Users/me/cmuxterm-hq/` -> `cmuxterm-hq`).
export function folderDisplayName(cwd: string | undefined): string | undefined {
  if (!cwd) return undefined;
  const trimmed = cwd.replace(/[\\/]+$/, "");
  if (!trimmed) return undefined;
  const last = trimmed.split(/[\\/]/).at(-1)?.trim();
  return last || undefined;
}

/// The Cloud environment whose name matches the selected folder or repo (case-insensitive; personal first).
export function matchingFolderEnvironment(
  environments: readonly CloudEnvironment[],
  cwd: string | undefined,
  repo?: string,
): CloudEnvironment | undefined {
  const candidates = [folderDisplayName(cwd), repo, repo?.split("/").at(-1)]
    .map((item) => item?.trim().toLowerCase())
    .filter((item): item is string => !!item);
  for (const target of candidates) {
    const matches = environments.filter((environment) => environment.name.trim().toLowerCase() === target);
    if (matches.length > 0) return matches.find((environment) => environment.scope === "personal") ?? matches[0];
  }
  return undefined;
}

/// The environment the chat starts in: its own pick when the account still has it, else an environment matching
/// the selected folder/repo, else the Default.
export function quickEnvironment(
  environments: readonly CloudEnvironment[],
  pick: string | undefined,
  cwd?: string,
  repo?: string,
): CloudEnvironment | undefined {
  if (pick && pick !== AUTO_ENVIRONMENT) {
    const picked = environments.find((environment) => environment.id === pick);
    if (picked) return picked;
  }
  const matched = matchingFolderEnvironment(environments, cwd, repo);
  if (matched) return matched;
  const auto = autoEnvironment(environments);
  return auto ? environments.find((environment) => environment.id === auto.id) : undefined;
}

/// Builds editable rows from a Cloud environment (plain variables first, then stored write-only secrets).
export function quickRowsFromEnvironment(environment: CloudEnvironment): QuickEnvRow[] {
  return [
    ...environment.env_vars.map((item): QuickEnvRow => ({ id: quickRowId(), name: item.name, value: item.value })),
    ...environment.secrets.map((item): QuickEnvRow => ({
      id: quickRowId(),
      name: item.name,
      value: "",
      storedSecret: true,
    })),
  ];
}

/// Merges pasted `.env` pairs into the editable rows at `index` (same Vercel semantics as `EnvironmentFields`).
export function mergeQuickRows(
  rows: readonly QuickEnvRow[],
  index: number,
  pairs: readonly DotenvPair[],
  replaceAt: boolean,
): QuickEnvRow[] {
  const target = rows[index];
  const canReplace = replaceAt && !target?.storedSecret;
  const merged = mergeDotenv(
    rows,
    index,
    pairs,
    (pair): QuickEnvRow => ({ id: quickRowId(), name: pair.name, value: pair.value }),
    canReplace,
  );
  return merged
    .filter((row) => row.id !== BLANK_ROW_ID || row.name !== "" || row.value !== "")
    .map((row) => (row.id === BLANK_ROW_ID ? { ...row, id: quickRowId() } : row));
}

/// What a paste added: the plain variables (`set`), key-shaped secret pairs (`secretPairs`, plus their `secret`
/// names), and names the platform would refuse (`invalid`).
export type QuickPaste = {
  set: EnvironmentVariable[];
  secretPairs: EnvironmentVariable[];
  secret: string[];
  invalid: string[];
};

/// The pairs in pasted text (`.env` lines, or one `KEY=value`), sorted into plain variables, key-shaped secrets,
/// and invalid names. Null when the text holds no `KEY=` line.
export function readQuickPaste(text: string): QuickPaste | null {
  const pairs = parseDotenv(text);
  if (!pairs) return null;
  const paste: QuickPaste = { set: [], secretPairs: [], secret: [], invalid: [] };
  for (const pair of pairs) {
    if (!NAME.test(pair.name)) paste.invalid.push(pair.name);
    else if (KEY_SHAPED.test(pair.name)) {
      paste.secretPairs.push(pair);
      paste.secret.push(pair.name);
    } else paste.set.push(pair);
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

export type QuickDraftBuild = {
  patch: EnvironmentPatch;
  hasChanges: boolean;
  invalid: string[];
  heldSecrets: string[];
};

/// Computes the `cloud.environment.update` patch from the editable KEY / VALUE rows.
export function buildQuickDraftPatch(
  environment: CloudEnvironment,
  draftRows: readonly QuickEnvRow[],
): QuickDraftBuild {
  const routes = secretRoutesSupported(environment);
  const invalid: string[] = [];
  const heldSecrets: string[] = [];
  const nonEmpty = draftRows.filter((row) => row.name.trim() !== "" || row.value !== "");

  // Deduplicate by trimmed name (last row wins, matching dotenv semantics).
  const ordered = new Map<string, QuickEnvRow>();
  for (const row of nonEmpty) {
    const name = row.name.trim();
    if (!NAME.test(name)) {
      if (name) invalid.push(name);
      else invalid.push("(empty)");
      continue;
    }
    ordered.delete(name);
    ordered.set(name, { ...row, name });
  }

  const nextEnvVars: EnvironmentVariable[] = [];
  const setSecrets: SecretWrite[] = [];
  const keptSecretNames = new Set<string>();

  for (const [name, row] of ordered) {
    const isSecret = row.storedSecret === true || KEY_SHAPED.test(name);
    if (isSecret) {
      keptSecretNames.add(name);
      if (row.storedSecret && row.value === "") continue;
      if (row.value === "") continue;
      if (routes) {
        const known = KNOWN_SECRET_HOSTS[name];
        const hosts = known ? secretHosts(known) : [];
        if (hosts.length > 0) setSecrets.push({ name, value: row.value, hosts });
        else heldSecrets.push(name);
      } else {
        setSecrets.push({ name, value: row.value });
      }
    } else {
      nextEnvVars.push({ name, value: row.value });
    }
  }

  const removeSecrets = environment.secrets
    .filter((secret) => !keptSecretNames.has(secret.name))
    .map((secret) => secret.name);

  const patch: EnvironmentPatch = {};
  const storedVars = environment.env_vars.map(({ name, value }) => ({ name, value }));
  if (JSON.stringify(nextEnvVars) !== JSON.stringify(storedVars)) patch.env_vars = nextEnvVars;
  if (setSecrets.length > 0) patch.set_secrets = setSecrets;
  if (removeSecrets.length > 0) patch.remove_secrets = removeSecrets;

  return { patch, hasChanges: Object.keys(patch).length > 0, invalid, heldSecrets };
}

/// Whether the draft differs from what the environment has: Save is offered only then.
export function quickChanged(environment: CloudEnvironment, draft: readonly EnvironmentVariable[]): boolean {
  const stored = environment.env_vars.map(({ name, value }) => ({ name, value }));
  return JSON.stringify(stored) !== JSON.stringify(draft.map(({ name, value }) => ({ name, value })));
}

/// Masks a value for placeholders: fixed-length dots so length reveals nothing.
export const MASKED_VALUE = "••••••••";
