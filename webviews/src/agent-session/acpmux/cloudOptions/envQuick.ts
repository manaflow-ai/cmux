// Cloud options > Environment variables: Vercel-style KEY/VALUE editor synced to the Cloud environment the chat
// starts in (its explicit pick, else a Cloud environment matching the selected folder/repo, else the Default Auto
// runs in). Pasting a `.env` into any Key input (or multi-line / blank Value input) fills rows immediately; Save
// writes plain variables to `env_vars`, key-shaped credentials to write-only `set_secrets` (with well-known hosts
// pre-filled when host-routed secrets are enabled), and removed secrets to `remove_secrets`.

import {
  secretHosts,
  secretRoutesSupported,
  type CloudEnvironment,
  type EnvironmentFile,
  type EnvironmentPatch,
  type EnvironmentVariable,
  type SecretWrite,
} from "../../../pages/cloud/environmentModel";
import { KEY_SHAPED, mergeDotenv, parseDotenv, type DotenvPair } from "../../../pages/shared/dotenv";
import { AUTO_ENVIRONMENT, autoEnvironment } from "../cloudEnvironmentChoice";
import { guessProjectRepo } from "../projectRepos";

/// The platform's rule for a variable's name (environmentModel.ts `validateEnvironment`).
const NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/// Catches credentials beyond `KEY_SHAPED` suffixes (`DATABASE_URL`, `REDIS_URL`, `STRIPE_KEY`, `SENTRY_DSN`,
/// `*_CREDENTIAL`, `*_AUTH`, `*_CERT`, `*_COOKIE`, ...) without matching unrelated words like `AUTHOR_NAME` or `KEYBOARD`.
const SECRET_EXACT_WORDS = new Set([
  "KEY",
  "KEYS",
  "PASS",
  "PRIVATE",
  "AUTH",
  "DSN",
  "COOKIE",
  "COOKIES",
  "SESSION",
  "SIGNING",
  "SALT",
  "CERT",
  "CERTS",
]);
const SECRET_PREFIX_WORDS = ["APIKEY", "SECRET", "TOKEN", "PASSWORD", "PASSWD", "CREDENTIAL"];
const SECRET_URL_MARKER_RE = /(?:DATABASE|DB|POSTGRES|MYSQL|REDIS|MONGO|AMQP)/;

export function looksSecretEnvName(name: string): boolean {
  const upper = name.trim().toUpperCase();
  if (!upper) return false;
  if (KEY_SHAPED.test(upper)) return true;
  let start = 0;
  const len = upper.length;
  while (start <= len) {
    const end = upper.indexOf("_", start);
    const word = end === -1 ? upper.slice(start) : upper.slice(start, end);
    if (word.length > 0) {
      if (SECRET_EXACT_WORDS.has(word)) return true;
      for (let i = 0; i < SECRET_PREFIX_WORDS.length; i += 1) {
        if (word.startsWith(SECRET_PREFIX_WORDS[i]!)) return true;
      }
    }
    if (end === -1) break;
    start = end + 1;
  }
  return upper.endsWith("_URL") && SECRET_URL_MARKER_RE.test(upper);
}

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

const TRAILING_SLASH_RE = /[\\/]+$/;

/// The selected folder's base name (`/Users/me/cmuxterm-hq/` -> `cmuxterm-hq`).
export function folderDisplayName(cwd: string | undefined): string | undefined {
  if (!cwd) return undefined;
  const trimmed = cwd.replace(TRAILING_SLASH_RE, "");
  if (!trimmed) return undefined;
  const slash = trimmed.lastIndexOf("/");
  const backslash = trimmed.lastIndexOf("\\");
  const sep = slash > backslash ? slash : backslash;
  const last = (sep >= 0 ? trimmed.slice(sep + 1) : trimmed).trim();
  return last || undefined;
}

/// The Cloud environment whose repo or name matches the selected folder or repo (case-insensitive; personal first).
export function matchingFolderEnvironment(
  environments: readonly CloudEnvironment[],
  cwd: string | undefined,
  repo?: string,
): CloudEnvironment | undefined {
  const repoLower = repo?.trim().toLowerCase();
  if (repoLower) {
    let first: CloudEnvironment | undefined;
    for (let i = 0; i < environments.length; i += 1) {
      const environment = environments[i]!;
      if (environment.repo?.trim().toLowerCase() === repoLower) {
        if (environment.scope === "personal") return environment;
        if (!first) first = environment;
      }
    }
    if (first) return first;
  }
  const guessedRepoName = cwd ? guessProjectRepo(cwd)?.name : undefined;
  const repoSlash = repo ? repo.lastIndexOf("/") : -1;
  const repoTail = repo ? (repoSlash >= 0 ? repo.slice(repoSlash + 1) : repo) : undefined;
  const rawCandidates = [folderDisplayName(cwd), guessedRepoName, repo, repoTail];
  for (let c = 0; c < rawCandidates.length; c += 1) {
    const target = rawCandidates[c]?.trim().toLowerCase();
    if (!target) continue;
    let first: CloudEnvironment | undefined;
    for (let i = 0; i < environments.length; i += 1) {
      const environment = environments[i]!;
      if (environment.name.trim().toLowerCase() === target) {
        if (environment.scope === "personal") return environment;
        if (!first) first = environment;
      }
    }
    if (first) return first;
  }
  return undefined;
}

/// True when an environment carries any non-default configuration that a Cloud v2 machine should apply.
export function environmentHasConfiguration(environment: CloudEnvironment): boolean {
  return (
    environment.env_vars.length > 0 ||
    environment.secrets.length > 0 ||
    (environment.files?.length ?? 0) > 0 ||
    Boolean(environment.setup_script?.trim()) ||
    environment.network.mode !== "full"
  );
}

/// Resolves the Cloud environment id to pass on a Cloud v2 chat start when none was explicitly overridden:
/// the matching project/folder/repo environment when one exists, else the Default environment only when it
/// carries variables, secrets, files, a setup script, or limited network access.
export function resolveCloudEnvironmentForStart(
  environments: readonly CloudEnvironment[],
  cwd: string | undefined,
  repo?: string,
): string | undefined {
  const matched = matchingFolderEnvironment(environments, cwd, repo);
  if (matched) return matched.id;
  const fallback = quickEnvironment(environments, undefined, cwd, repo);
  return fallback && environmentHasConfiguration(fallback) ? fallback.id : undefined;
}

let cachedEnvironments: CloudEnvironment[] = [];
let cachedEnvironmentsAt = 0;
let environmentsInFlight: Promise<CloudEnvironment[]> | null = null;

export function publishCloudEnvironments(environments: readonly CloudEnvironment[]): void {
  cachedEnvironments = [...environments];
  cachedEnvironmentsAt = Date.now();
}

export function cachedCloudEnvironmentForStart(cwd: string | undefined, repo?: string): string | undefined {
  return resolveCloudEnvironmentForStart(cachedEnvironments, cwd, repo);
}

export function refreshCloudEnvironments(
  call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
  maxAgeMs = 10_000,
): Promise<CloudEnvironment[]> {
  if (cachedEnvironmentsAt > 0 && Date.now() - cachedEnvironmentsAt < maxAgeMs) {
    return Promise.resolve(cachedEnvironments);
  }
  if (environmentsInFlight) return environmentsInFlight;
  const req = call("cloud.environment.list", {})
    .then((list) => {
      if (Array.isArray(list)) publishCloudEnvironments(list as CloudEnvironment[]);
      return cachedEnvironments;
    })
    .catch(() => cachedEnvironments)
    .finally(() => {
      if (environmentsInFlight === req) environmentsInFlight = null;
    });
  environmentsInFlight = req;
  return req;
}

export function resetCloudEnvironmentCacheForTest(): void {
  cachedEnvironments = [];
  cachedEnvironmentsAt = 0;
  environmentsInFlight = null;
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
  const out: QuickEnvRow[] = [];
  for (let i = 0; i < environment.env_vars.length; i += 1) {
    const item = environment.env_vars[i]!;
    out.push({ id: quickRowId(), name: item.name, value: item.value });
  }
  for (let i = 0; i < environment.secrets.length; i += 1) {
    const item = environment.secrets[i]!;
    out.push({ id: quickRowId(), name: item.name, value: "", storedSecret: true });
  }
  return out;
}

/// Merges pasted `.env` pairs into the editable rows at `index` (same Vercel semantics as `EnvironmentFields`),
/// dropping excess empty placeholder slots so the viewport stays cleanly padded.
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
  const out: QuickEnvRow[] = [];
  for (let i = 0; i < merged.length; i += 1) {
    const row = merged[i]!;
    if (row.name !== "" || row.value !== "" || row.storedSecret === true) {
      out.push(row.id === BLANK_ROW_ID ? { ...row, id: quickRowId() } : row);
    }
  }
  return out;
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
    else if (looksSecretEnvName(pair.name)) {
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
  const pastedFirst = new Map<string, EnvironmentVariable>();
  for (let i = 0; i < pasted.length; i += 1) {
    const pair = pasted[i]!;
    if (!pastedFirst.has(pair.name)) pastedFirst.set(pair.name, pair);
  }
  const existing = new Set<string>();
  const out: EnvironmentVariable[] = [];
  for (let i = 0; i < variables.length; i += 1) {
    const variable = variables[i]!;
    existing.add(variable.name);
    const replacement = pastedFirst.get(variable.name) ?? variable;
    out.push({ name: replacement.name, value: replacement.value });
  }
  for (let i = 0; i < pasted.length; i += 1) {
    const pair = pasted[i]!;
    if (!existing.has(pair.name)) out.push({ name: pair.name, value: pair.value });
  }
  return out;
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
  // Deduplicate by trimmed name (last row wins, matching dotenv semantics).
  const ordered = new Map<string, QuickEnvRow>();
  for (let i = 0; i < draftRows.length; i += 1) {
    const row = draftRows[i]!;
    const name = row.name.trim();
    if (name === "" && row.value === "") continue;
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
    const isSecret = row.storedSecret === true || looksSecretEnvName(name);
    if (isSecret) {
      keptSecretNames.add(name);
      if (row.storedSecret && row.value === "") continue;
      if (row.value === "") continue;
      const known = KNOWN_SECRET_HOSTS[name];
      const hosts = known ? secretHosts(known) : [];
      // Fail closed on hostless or unknown-host credentials: only write secrets when the environment supports
      // host-routed vault grants and the credential has known pinned hosts.
      if (routes && hosts.length > 0) setSecrets.push({ name, value: row.value, hosts });
      else heldSecrets.push(name);
    } else {
      nextEnvVars.push({ name, value: row.value });
    }
  }

  const removeSecrets: string[] = [];
  for (let i = 0; i < environment.secrets.length; i += 1) {
    const secret = environment.secrets[i]!;
    if (!keptSecretNames.has(secret.name)) removeSecrets.push(secret.name);
  }

  const patch: EnvironmentPatch = {};
  if (!sameEnvVars(nextEnvVars, environment.env_vars)) patch.env_vars = nextEnvVars;
  if (setSecrets.length > 0) patch.set_secrets = setSecrets;
  if (removeSecrets.length > 0) patch.remove_secrets = removeSecrets;

  return { patch, hasChanges: Object.keys(patch).length > 0, invalid, heldSecrets };
}

function sameEnvVars(a: readonly EnvironmentVariable[], b: readonly EnvironmentVariable[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i]!.name !== b[i]!.name || a[i]!.value !== b[i]!.value) return false;
  }
  return true;
}

function sameEnvFiles(a: readonly EnvironmentFile[], b: readonly EnvironmentFile[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i]!.path !== b[i]!.path || a[i]!.content !== b[i]!.content) return false;
  }
  return true;
}

/// Whether the draft differs from what the environment has: Save is offered only then.
export function quickChanged(environment: CloudEnvironment, draft: readonly EnvironmentVariable[]): boolean {
  return !sameEnvVars(environment.env_vars, draft);
}

/// Masks a value for placeholders: fixed-length dots so length reveals nothing.
export const MASKED_VALUE = "••••••••";

/// Root directory key (rendered as `/`); nested directories are normalized relative paths like `apps/web`.
export const ROOT_DIRECTORY = "";

/// Normalizes a user-typed directory path (`./apps/web/`, `apps/web/.env` -> `apps/web`, `/` -> `""`).
/// Returns null for invalid traversal (`..`) or control characters.
export function normalizeDirectory(raw: string): string | null {
  const cleaned = raw.trim().replaceAll("\\", "/");
  for (let i = 0; i < cleaned.length; i += 1) {
    const code = cleaned.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return null;
  }
  let stripped = cleaned
    .replace(/^(\.\/)+/, "")
    .replace(/^\/+|\/+$/g, "")
    .replace(/\/{2,}/g, "/");
  if (stripped === "" || stripped === ".") return ROOT_DIRECTORY;
  if (stripped === ".env") return ROOT_DIRECTORY;
  if (stripped.endsWith("/.env")) stripped = stripped.slice(0, -5).replace(/\/+$/g, "");
  if (stripped === "" || stripped === ".") return ROOT_DIRECTORY;
  const parts = stripped.split("/");
  if (parts.some((part) => part === "" || part === "." || part === "..")) return null;
  return parts.join("/");
}

/// Relative `.env` path in `environment.files` for a non-root directory (`apps/web` -> `apps/web/.env`).
export const directoryEnvFilePath = (directory: string) => `${directory}/.env`;

/// All nested directories that currently have a `<dir>/.env` file stored on this environment.
export function nestedEnvDirectories(environment: CloudEnvironment): string[] {
  const dirs = new Set<string>();
  for (const file of environment.files ?? []) {
    const normalized = file.path
      .replaceAll("\\", "/")
      .replace(/^(\.\/)+/, "")
      .replace(/^\/+/, "");
    if (!normalized.endsWith("/.env")) continue;
    const dir = normalizeDirectory(normalized.slice(0, -5));
    if (dir) dirs.add(dir);
  }
  return [...dirs].sort();
}

/// Editable rows for a directory: root (`""`) reads `env_vars` + `secrets`; a nested directory reads `<dir>/.env`.
export function quickRowsForDirectory(environment: CloudEnvironment, directory: string): QuickEnvRow[] {
  if (directory === ROOT_DIRECTORY) return quickRowsFromEnvironment(environment);
  const target = directoryEnvFilePath(directory);
  const file = (environment.files ?? []).find(
    (entry) =>
      entry.path
        .replaceAll("\\", "/")
        .replace(/^(\.\/)+/, "")
        .replace(/^\/+/, "") === target,
  );
  if (!file?.content) return [];
  const pairs = parseDotenv(file.content);
  if (!pairs) return [];
  return pairs.map((pair): QuickEnvRow => ({ id: quickRowId(), name: pair.name, value: pair.value }));
}

/// Serializes variables as a clean `.env` file.
export function formatDotenv(variables: readonly EnvironmentVariable[]): string {
  if (variables.length === 0) return "";
  return (
    variables
      .map(({ name, value }) => {
        const needsQuotes = value === "" || /[\s#"'`\\\r\n]/.test(value);
        if (!needsQuotes) return `${name}=${value}`;
        const escaped = value
          .replaceAll("\\", "\\\\")
          .replaceAll('"', '\\"')
          .replaceAll("\n", "\\n")
          .replaceAll("\r", "\\r");
        return `${name}="${escaped}"`;
      })
      .join("\n") + "\n"
  );
}

/// Computes the `cloud.environment.update` patch for either root (`env_vars`/`secrets`) or a nested directory (`files`).
export function buildQuickDirectoryPatch(
  environment: CloudEnvironment,
  directory: string,
  draftRows: readonly QuickEnvRow[],
): QuickDraftBuild {
  if (directory === ROOT_DIRECTORY) return buildQuickDraftPatch(environment, draftRows);
  const invalid: string[] = [];
  const nonEmpty = draftRows.filter((row) => row.name.trim() !== "" || row.value !== "");
  const ordered = new Map<string, EnvironmentVariable>();
  for (const row of nonEmpty) {
    const name = row.name.trim();
    if (!NAME.test(name)) {
      invalid.push(name || "(empty)");
      continue;
    }
    ordered.delete(name);
    ordered.set(name, { name, value: row.value });
  }
  const target = directoryEnvFilePath(directory);
  const existingFiles = (environment.files ?? []).map((file): EnvironmentFile => ({
    path: file.path,
    ...(file.content !== undefined ? { content: file.content } : {}),
  }));
  const otherFiles = existingFiles.filter(
    (file) =>
      file.path
        .replaceAll("\\", "/")
        .replace(/^(\.\/)+/, "")
        .replace(/^\/+/, "") !== target,
  );
  const content = formatDotenv([...ordered.values()]);
  const nextFiles = content ? [...otherFiles, { path: target, content }] : otherFiles;
  const changed = !sameEnvFiles(nextFiles, existingFiles);
  const patch: EnvironmentPatch = changed ? { files: nextFiles } : {};
  return { patch, hasChanges: changed, invalid, heldSecrets: [] };
}

/// Computes the `cloud.environment.update` patch that renames a nested `<oldDir>/.env` file to `<newDir>/.env`.
export function buildQuickDirectoryRenamePatch(
  environment: CloudEnvironment,
  oldDir: string,
  newDir: string,
  activeDraftRows?: readonly QuickEnvRow[],
): QuickDraftBuild {
  if (oldDir === newDir || oldDir === ROOT_DIRECTORY || newDir === ROOT_DIRECTORY) {
    return { patch: {}, hasChanges: false, invalid: [], heldSecrets: [] };
  }
  const oldPath = directoryEnvFilePath(oldDir);
  const newPath = directoryEnvFilePath(newDir);
  const clean = (path: string) =>
    path
      .replaceAll("\\", "/")
      .replace(/^(\.\/)+/, "")
      .replace(/^\/+/, "");
  const existingFiles = (environment.files ?? []).map((file): EnvironmentFile => ({
    path: file.path,
    ...(file.content !== undefined ? { content: file.content } : {}),
  }));
  const invalid: string[] = [];
  const sourceVars: EnvironmentVariable[] = [];
  if (activeDraftRows) {
    const ordered = new Map<string, string>();
    for (const row of activeDraftRows) {
      if (row.name.trim() === "" && row.value === "") continue;
      const name = row.name.trim();
      if (!NAME.test(name)) {
        invalid.push(name || "(empty)");
        continue;
      }
      ordered.delete(name);
      ordered.set(name, row.value);
    }
    for (const [name, value] of ordered) sourceVars.push({ name, value });
  } else {
    for (const row of quickRowsForDirectory(environment, oldDir)) {
      sourceVars.push({ name: row.name, value: row.value });
    }
  }
  const merged = new Map<string, string>();
  for (const row of quickRowsForDirectory(environment, newDir)) merged.set(row.name, row.value);
  for (const item of sourceVars) {
    merged.delete(item.name);
    merged.set(item.name, item.value);
  }
  const otherFiles = existingFiles.filter((file) => {
    const cleaned = clean(file.path);
    return cleaned !== oldPath && cleaned !== newPath;
  });
  const content = formatDotenv([...merged].map(([name, value]) => ({ name, value })));
  const nextFiles = content ? [...otherFiles, { path: newPath, content }] : otherFiles;
  const changed = !sameEnvFiles(nextFiles, existingFiles);
  return { patch: changed ? { files: nextFiles } : {}, hasChanges: changed, invalid, heldSecrets: [] };
}
