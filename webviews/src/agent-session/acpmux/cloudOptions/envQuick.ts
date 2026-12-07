// Cloud options > Environment variables: a quick look at, and quick setup of, the variables a new Cloud chat's
// machine gets. They live on the Cloud environment the chat starts in (its pick, else a Cloud environment matching
// the selected folder, else the Default Auto runs in, cloudEnvironmentChoice.ts `autoEnvironment`), the exact same
// store Settings > Projects & Setup edits. A paste of `.env` text saves plain variables to `env_vars` and
// key-shaped credentials (`*_API_KEY`, `*_TOKEN`, `*_SECRET`, ...) directly as write-only `set_secrets` (with
// well-known hosts pre-filled when host-routed secrets are enabled; unknown-host secrets on routed deployments stay
// out of the save and send the person to Projects & Setup).

import {
  secretHosts,
  secretRoutesSupported,
  type CloudEnvironment,
  type EnvironmentPatch,
  type EnvironmentVariable,
  type SecretWrite,
} from "../../../pages/cloud/environmentModel";
import { KEY_SHAPED, parseDotenv } from "../../../pages/shared/dotenv";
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

/// The selected folder's base name (`/Users/me/cmuxterm-hq/` -> `cmuxterm-hq`).
export function folderDisplayName(cwd: string | undefined): string | undefined {
  if (!cwd) return undefined;
  const trimmed = cwd.replace(/[\\/]+$/, "");
  if (!trimmed) return undefined;
  const last = trimmed.split(/[\\/]/).at(-1)?.trim();
  return last || undefined;
}

/// The Cloud environment whose name matches the selected folder (case-insensitive; personal first).
export function matchingFolderEnvironment(
  environments: readonly CloudEnvironment[],
  cwd: string | undefined,
): CloudEnvironment | undefined {
  const folder = folderDisplayName(cwd)?.toLowerCase();
  if (!folder) return undefined;
  const matches = environments.filter((environment) => environment.name.trim().toLowerCase() === folder);
  return matches.find((environment) => environment.scope === "personal") ?? matches[0];
}

/// The environment the chat starts in: its own pick when the account still has it, else an environment matching
/// the selected folder (`cwd`), else the Default.
export function quickEnvironment(
  environments: readonly CloudEnvironment[],
  pick: string | undefined,
  cwd?: string,
): CloudEnvironment | undefined {
  if (pick && pick !== AUTO_ENVIRONMENT) {
    const picked = environments.find((environment) => environment.id === pick);
    if (picked) return picked;
  }
  const matched = matchingFolderEnvironment(environments, cwd);
  if (matched) return matched;
  const auto = autoEnvironment(environments);
  return auto ? environments.find((environment) => environment.id === auto.id) : undefined;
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

/// Builds a `cloud.environment.update` patch from a quick `.env` paste. Plain variables merge into `env_vars`;
/// key-shaped credentials route directly into `set_secrets` (auto-filling known hosts when host routing is
/// enabled, and returning any unknown-host secret names in `heldSecrets` so the panel can point to Projects & Setup).
export function buildQuickPastePatch(
  environment: CloudEnvironment,
  paste: QuickPaste,
): { patch: EnvironmentPatch; heldSecrets: string[] } {
  const routes = secretRoutesSupported(environment);
  const patch: EnvironmentPatch = {};
  const setSecrets: SecretWrite[] = [];
  const heldSecrets: string[] = [];

  for (const entry of paste.secretPairs) {
    if (routes) {
      const known = KNOWN_SECRET_HOSTS[entry.name];
      const hosts = known ? secretHosts(known) : [];
      if (hosts.length > 0) setSecrets.push({ name: entry.name, value: entry.value, hosts });
      else heldSecrets.push(entry.name);
    } else {
      setSecrets.push({ name: entry.name, value: entry.value });
    }
  }

  const savedSecretNames = new Set(setSecrets.map((entry) => entry.name));
  if (paste.set.length > 0 || environment.env_vars.some((item) => savedSecretNames.has(item.name))) {
    const base = environment.env_vars.filter((item) => !savedSecretNames.has(item.name));
    patch.env_vars = withPasted(base, paste.set);
  }
  if (setSecrets.length > 0) patch.set_secrets = setSecrets;

  return { patch, heldSecrets };
}

/// Whether the draft differs from what the environment has: Save is offered only then.
export function quickChanged(environment: CloudEnvironment, draft: readonly EnvironmentVariable[]): boolean {
  const stored = environment.env_vars.map(({ name, value }) => ({ name, value }));
  return JSON.stringify(stored) !== JSON.stringify(draft.map(({ name, value }) => ({ name, value })));
}

/// Masks a value for the row: the same dots for every value, so its length says nothing about it.
export const MASKED_VALUE = "••••••••";
