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
import { mergeDotenv, parseDotenv, type DotenvPair } from "../../../pages/shared/dotenv";
import { AUTO_ENVIRONMENT, autoEnvironment } from "../cloudEnvironmentChoice";
import { guessProjectRepo } from "../projectRepos";

/// The platform's rule for a variable's name (environmentModel.ts `validateEnvironment`).
function isValidEnvName(name: string): boolean {
  const len = name.length;
  if (len === 0) return false;
  const c0 = name.charCodeAt(0);
  if (!((c0 >= 65 && c0 <= 90) || (c0 >= 97 && c0 <= 122) || c0 === 95)) return false;
  for (let i = 1; i < len; i += 1) {
    const c = name.charCodeAt(i);
    if (!((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95)) return false;
  }
  return true;
}

/// Catches credentials beyond `KEY_SHAPED` suffixes (`DATABASE_URL`, `REDIS_URL`, `STRIPE_KEY`, `SENTRY_DSN`,
/// `*_CREDENTIAL`, `*_AUTH`, `*_CERT`, `*_COOKIE`, ...) without matching unrelated words like `AUTHOR_NAME` or `KEYBOARD`.
const DOTENV_QUOTE_RE = /[\s#"'`\\\r\n]/;

function trimUpperAsciiFast(name: string): string {
  const len = name.length;
  if (len === 0) return "";
  const first = name.charCodeAt(0);
  const last = name.charCodeAt(len - 1);
  const trimmed = first <= 32 || first >= 128 || last <= 32 || last >= 128 ? name.trim() : name;
  for (let i = 0; i < trimmed.length; i += 1) {
    const c = trimmed.charCodeAt(i);
    if ((c >= 97 && c <= 122) || c >= 128) return trimmed.toUpperCase();
  }
  return trimmed;
}

function trimLowerAsciiFast(text: string): string {
  const len = text.length;
  if (len === 0) return "";
  const first = text.charCodeAt(0);
  const last = text.charCodeAt(len - 1);
  const trimmed = first <= 32 || first >= 128 || last <= 32 || last >= 128 ? text.trim() : text;
  for (let i = 0; i < trimmed.length; i += 1) {
    const c = trimmed.charCodeAt(i);
    if ((c >= 65 && c <= 90) || c >= 128) return trimmed.toLowerCase();
  }
  return trimmed;
}

function isSecretWord(upper: string, start: number, wordLen: number): boolean {
  if (wordLen < 3) return false;
  switch (upper.charCodeAt(start)) {
    case 65: // A: AUTH, APIKEY*
      if (wordLen === 4 && upper.startsWith("AUTH", start)) return true;
      return wordLen >= 6 && upper.startsWith("APIKEY", start);
    case 67: // C: CERT, CERTS, COOKIE, COOKIES, CREDENTIAL*
      if (wordLen === 4 && upper.startsWith("CERT", start)) return true;
      if (wordLen === 5 && upper.startsWith("CERTS", start)) return true;
      if (wordLen === 6 && upper.startsWith("COOKIE", start)) return true;
      if (wordLen === 7 && upper.startsWith("COOKIES", start)) return true;
      return wordLen >= 10 && upper.startsWith("CREDENTIAL", start);
    case 68: // D: DSN
      return wordLen === 3 && upper.startsWith("DSN", start);
    case 75: // K: KEY, KEYS
      if (wordLen === 3 && upper.startsWith("KEY", start)) return true;
      return wordLen === 4 && upper.startsWith("KEYS", start);
    case 80: // P: PASS, PRIVATE, PASSWORD*, PASSWD*
      if (wordLen === 4 && upper.startsWith("PASS", start)) return true;
      if (wordLen === 7 && upper.startsWith("PRIVATE", start)) return true;
      if (wordLen >= 6 && upper.startsWith("PASSWD", start)) return true;
      return wordLen >= 8 && upper.startsWith("PASSWORD", start);
    case 83: // S: SALT, SESSION, SIGNING, SECRET*
      if (wordLen === 4 && upper.startsWith("SALT", start)) return true;
      if (wordLen === 7 && (upper.startsWith("SESSION", start) || upper.startsWith("SIGNING", start))) return true;
      return wordLen >= 6 && upper.startsWith("SECRET", start);
    case 84: // T: TOKEN*
      return wordLen >= 5 && upper.startsWith("TOKEN", start);
    default:
      return false;
  }
}

function hasSecretUrlMarker(upper: string): boolean {
  return (
    upper.includes("DATABASE") ||
    upper.includes("DB") ||
    upper.includes("POSTGRES") ||
    upper.includes("MYSQL") ||
    upper.includes("REDIS") ||
    upper.includes("MONGO") ||
    upper.includes("AMQP")
  );
}

export function looksSecretEnvName(name: string): boolean {
  const upper = trimUpperAsciiFast(name);
  const len = upper.length;
  if (len === 0) return false;
  let start = 0;
  while (start <= len) {
    const end = upper.indexOf("_", start);
    const wordEnd = end === -1 ? len : end;
    if (isSecretWord(upper, start, wordEnd - start)) return true;
    if (end === -1) break;
    start = end + 1;
  }
  return upper.endsWith("_URL") && hasSecretUrlMarker(upper);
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

/// The selected folder's base name (`/Users/me/cmuxterm-hq/` -> `cmuxterm-hq`).
export function folderDisplayName(cwd: string | undefined): string | undefined {
  if (!cwd) return undefined;
  let end = cwd.length;
  while (end > 0) {
    const c = cwd.charCodeAt(end - 1);
    if (c === 47 || c === 92) end -= 1;
    else break;
  }
  if (end === 0) return undefined;
  let start = end;
  while (start > 0) {
    const c = cwd.charCodeAt(start - 1);
    if (c === 47 || c === 92) break;
    start -= 1;
  }
  const seg = start === 0 && end === cwd.length ? cwd : cwd.slice(start, end);
  if (seg.length === 0) return undefined;
  const first = seg.charCodeAt(0);
  const lastChar = seg.charCodeAt(seg.length - 1);
  if (first > 32 && first < 127 && lastChar > 32 && lastChar < 127) return seg;
  const trimmed = seg.trim();
  return trimmed || undefined;
}

function findEnvByName(environments: readonly CloudEnvironment[], target: string): CloudEnvironment | undefined {
  let first: CloudEnvironment | undefined;
  for (let i = 0; i < environments.length; i += 1) {
    const env = environments[i]!;
    if (trimLowerAsciiFast(env.name) === target) {
      if (env.scope === "personal") return env;
      if (first === undefined) first = env;
    }
  }
  return first;
}

/// The Cloud environment whose repo or name matches the selected folder or repo (case-insensitive; personal first).
export function matchingFolderEnvironment(
  environments: readonly CloudEnvironment[],
  cwd: string | undefined,
  repo?: string,
): CloudEnvironment | undefined {
  const len = environments.length;
  if (len === 0) return undefined;
  const repoLower = repo ? trimLowerAsciiFast(repo) : "";
  if (repoLower) {
    let first: CloudEnvironment | undefined;
    for (let i = 0; i < len; i += 1) {
      const env = environments[i]!;
      if (env.repo && trimLowerAsciiFast(env.repo) === repoLower) {
        if (env.scope === "personal") return env;
        if (first === undefined) first = env;
      }
    }
    if (first !== undefined) return first;
  }
  const c0Raw = folderDisplayName(cwd);
  const c0 = c0Raw ? trimLowerAsciiFast(c0Raw) : "";
  if (c0) {
    const hit = findEnvByName(environments, c0);
    if (hit) return hit;
  }
  const guessedRepoName = cwd ? guessProjectRepo(cwd)?.name : undefined;
  const c1 = guessedRepoName ? trimLowerAsciiFast(guessedRepoName) : "";
  if (c1 && c1 !== c0) {
    const hit = findEnvByName(environments, c1);
    if (hit) return hit;
  }
  if (repoLower && repoLower !== c0 && repoLower !== c1) {
    const hit = findEnvByName(environments, repoLower);
    if (hit) return hit;
  }
  if (repo) {
    const slash = repo.lastIndexOf("/");
    const tail = slash >= 0 ? trimLowerAsciiFast(repo.slice(slash + 1)) : repoLower;
    if (tail && tail !== c0 && tail !== c1 && tail !== repoLower) {
      const hit = findEnvByName(environments, tail);
      if (hit) return hit;
    }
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
  const auto = autoEnvironment(environments);
  if (!auto) return undefined;
  let fallback: CloudEnvironment | undefined;
  for (let i = 0; i < environments.length; i += 1) {
    if (environments[i]!.id === auto.id) {
      fallback = environments[i]!;
      break;
    }
  }
  return fallback && environmentHasConfiguration(fallback) ? fallback.id : undefined;
}

let cachedEnvironments: CloudEnvironment[] = [];
let cachedEnvironmentsAt = 0;
let environmentsInFlight: Promise<CloudEnvironment[]> | null = null;

export function publishCloudEnvironments(environments: readonly CloudEnvironment[]): void {
  cachedEnvironments = environments.slice();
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
    for (let i = 0; i < environments.length; i += 1) {
      const environment = environments[i]!;
      if (environment.id === pick) return environment;
    }
  }
  const matched = matchingFolderEnvironment(environments, cwd, repo);
  if (matched) return matched;
  const auto = autoEnvironment(environments);
  if (!auto) return undefined;
  for (let i = 0; i < environments.length; i += 1) {
    const environment = environments[i]!;
    if (environment.id === auto.id) return environment;
  }
  return undefined;
}

/// Builds editable rows from a Cloud environment (plain variables first, then stored write-only secrets).
export function quickRowsFromEnvironment(environment: CloudEnvironment): QuickEnvRow[] {
  const vars = environment.env_vars;
  const secrets = environment.secrets;
  const out: QuickEnvRow[] = [];
  for (let i = 0; i < vars.length; i += 1) {
    const item = vars[i]!;
    out.push({ id: quickRowId(), name: item.name, value: item.value });
  }
  for (let i = 0; i < secrets.length; i += 1) {
    const item = secrets[i]!;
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
  for (let i = 0; i < pairs.length; i += 1) {
    const pair = pairs[i]!;
    if (!isValidEnvName(pair.name)) paste.invalid.push(pair.name);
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
    if (!isValidEnvName(name)) {
      invalid.push(name || "(empty)");
      continue;
    }
    ordered.delete(name);
    ordered.set(name, row);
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
  const envSecrets = environment.secrets;
  for (let i = 0; i < envSecrets.length; i += 1) {
    const secret = envSecrets[i]!;
    if (!keptSecretNames.has(secret.name)) removeSecrets.push(secret.name);
  }

  const patch: EnvironmentPatch = {};
  let hasChanges = false;
  if (!sameEnvVars(nextEnvVars, environment.env_vars)) {
    patch.env_vars = nextEnvVars;
    hasChanges = true;
  }
  if (setSecrets.length > 0) {
    patch.set_secrets = setSecrets;
    hasChanges = true;
  }
  if (removeSecrets.length > 0) {
    patch.remove_secrets = removeSecrets;
    hasChanges = true;
  }

  return { patch, hasChanges, invalid, heldSecrets };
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

function cleanRelativePath(path: string): string {
  const normalized = path.indexOf("\\") === -1 ? path : path.replaceAll("\\", "/");
  const len = normalized.length;
  let i = 0;
  while (i + 1 < len && normalized.charCodeAt(i) === 46 && normalized.charCodeAt(i + 1) === 47) {
    i += 2;
  }
  while (i < len && normalized.charCodeAt(i) === 47) {
    i += 1;
  }
  return i === 0 ? normalized : normalized.slice(i);
}

/// Normalizes a user-typed directory path (`./apps/web/`, `apps/web/.env` -> `apps/web`, `/` -> `""`).
/// Returns null for invalid traversal (`..`) or control characters.
export function normalizeDirectory(raw: string): string | null {
  const len0 = raw.length;
  const trimmed =
    len0 > 0 &&
    raw.charCodeAt(0) > 32 &&
    raw.charCodeAt(0) < 127 &&
    raw.charCodeAt(len0 - 1) > 32 &&
    raw.charCodeAt(len0 - 1) < 127
      ? raw
      : raw.trim();
  const len = trimmed.length;
  let hasBackslash = false;
  for (let i = 0; i < len; i += 1) {
    const code = trimmed.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return null;
    if (code === 92) hasBackslash = true;
  }
  const cleaned = hasBackslash ? trimmed.replaceAll("\\", "/") : trimmed;
  let start = 0;
  while (start + 1 < len && cleaned.charCodeAt(start) === 46 && cleaned.charCodeAt(start + 1) === 47) {
    start += 2;
  }
  while (start < len && cleaned.charCodeAt(start) === 47) {
    start += 1;
  }
  let end = len;
  while (end > start && cleaned.charCodeAt(end - 1) === 47) {
    end -= 1;
  }
  if (start === end) return ROOT_DIRECTORY;
  if (end - start === 1 && cleaned.charCodeAt(start) === 46) return ROOT_DIRECTORY;
  if (end - start === 4 && cleaned.startsWith(".env", start)) return ROOT_DIRECTORY;

  // Fast validation pass: check segments for `.`, `..`, duplicate slashes, and trailing `/.env` without building a new string.
  let hasDupSlash = false;
  let segCount = 0;
  let lastSegStart = -1;
  let lastSegEnd = -1;
  let prevSegEnd = start;
  let i = start;
  while (i < end) {
    if (cleaned.charCodeAt(i) === 47) {
      hasDupSlash = true;
      i += 1;
      continue;
    }
    const segStart = i;
    while (i < end && cleaned.charCodeAt(i) !== 47) i += 1;
    const segEnd = i;
    const segLen = segEnd - segStart;
    if (segLen === 1 && cleaned.charCodeAt(segStart) === 46) return null;
    if (segLen === 2 && cleaned.charCodeAt(segStart) === 46 && cleaned.charCodeAt(segStart + 1) === 46) {
      return null;
    }
    if (segCount > 0) prevSegEnd = lastSegEnd;
    lastSegStart = segStart;
    lastSegEnd = segEnd;
    segCount += 1;
    if (i < end && cleaned.charCodeAt(i) === 47) {
      i += 1;
      if (i < end && cleaned.charCodeAt(i) === 47) hasDupSlash = true;
    }
  }

  const dropTrailingEnv = segCount > 1 && lastSegEnd - lastSegStart === 4 && cleaned.startsWith(".env", lastSegStart);
  if (!hasDupSlash) {
    const sliceEnd = dropTrailingEnv ? prevSegEnd : end;
    if (start === 0 && sliceEnd === len) return cleaned;
    return cleaned.slice(start, sliceEnd);
  }

  // Collapse duplicate slashes only when present.
  const limit = dropTrailingEnv ? prevSegEnd : end;
  let out = "";
  let first = true;
  let k = start;
  while (k < limit) {
    if (cleaned.charCodeAt(k) === 47) {
      k += 1;
      continue;
    }
    const segStart = k;
    while (k < limit && cleaned.charCodeAt(k) !== 47) k += 1;
    if (first) {
      out = cleaned.slice(segStart, k);
      first = false;
    } else {
      out += `/${cleaned.slice(segStart, k)}`;
    }
  }
  return out;
}

/// Relative `.env` path in `environment.files` for a non-root directory (`apps/web` -> `apps/web/.env`).
export const directoryEnvFilePath = (directory: string) => `${directory}/.env`;

/// All nested directories that currently have a `<dir>/.env` file stored on this environment.
export function nestedEnvDirectories(environment: CloudEnvironment): string[] {
  const files = environment.files;
  if (!files || files.length === 0) return [];
  const dirs = new Set<string>();
  for (let i = 0; i < files.length; i += 1) {
    const normalized = cleanRelativePath(files[i]!.path);
    if (!normalized.endsWith("/.env")) continue;
    const dir = normalizeDirectory(normalized.slice(0, -5));
    if (dir) dirs.add(dir);
  }
  if (dirs.size <= 1) return Array.from(dirs);
  return Array.from(dirs).sort();
}

/// Editable rows for a directory: root (`""`) reads `env_vars` + `secrets`; a nested directory reads `<dir>/.env`.
export function quickRowsForDirectory(environment: CloudEnvironment, directory: string): QuickEnvRow[] {
  if (directory === ROOT_DIRECTORY) return quickRowsFromEnvironment(environment);
  const files = environment.files;
  if (!files || files.length === 0) return [];
  const target = directoryEnvFilePath(directory);
  let content: string | undefined;
  for (let i = 0; i < files.length; i += 1) {
    const entry = files[i]!;
    if (cleanRelativePath(entry.path) === target) {
      content = entry.content;
      break;
    }
  }
  if (!content) return [];
  const pairs = parseDotenv(content);
  if (!pairs) return [];
  const out: QuickEnvRow[] = [];
  for (let i = 0; i < pairs.length; i += 1) {
    const pair = pairs[i]!;
    out.push({ id: quickRowId(), name: pair.name, value: pair.value });
  }
  return out;
}

function escapeDotenvValue(value: string): string {
  const len = value.length;
  let out = "";
  let last = 0;
  for (let i = 0; i < len; i += 1) {
    const c = value.charCodeAt(i);
    let rep: string;
    if (c === 92) rep = "\\\\";
    else if (c === 34) rep = '\\"';
    else if (c === 10) rep = "\\n";
    else if (c === 13) rep = "\\r";
    else continue;
    if (last < i) out += value.slice(last, i);
    out += rep;
    last = i + 1;
  }
  if (last === 0) return value;
  if (last < len) out += value.slice(last);
  return out;
}

function needsDotenvQuotes(value: string): boolean {
  const len = value.length;
  if (len === 0) return true;
  for (let i = 0; i < len; i += 1) {
    const c = value.charCodeAt(i);
    if ((c >= 9 && c <= 13) || c === 32 || c === 34 || c === 35 || c === 39 || c === 92 || c === 96) {
      return true;
    }
    if (c >= 128) return DOTENV_QUOTE_RE.test(value);
  }
  return false;
}

/// Serializes variables as a clean `.env` file.
export function formatDotenv(variables: readonly EnvironmentVariable[]): string {
  const len = variables.length;
  if (len === 0) return "";
  let out = "";
  for (let i = 0; i < len; i += 1) {
    const { name, value } = variables[i]!;
    if (needsDotenvQuotes(value)) {
      out += `${name}="${escapeDotenvValue(value)}"\n`;
    } else {
      out += `${name}=${value}\n`;
    }
  }
  return out;
}

function formatDotenvMap(ordered: ReadonlyMap<string, string>): string {
  if (ordered.size === 0) return "";
  let out = "";
  for (const [name, value] of ordered) {
    if (needsDotenvQuotes(value)) {
      out += `${name}="${escapeDotenvValue(value)}"\n`;
    } else {
      out += `${name}=${value}\n`;
    }
  }
  return out;
}

/// Computes the `cloud.environment.update` patch for either root (`env_vars`/`secrets`) or a nested directory (`files`).
export function buildQuickDirectoryPatch(
  environment: CloudEnvironment,
  directory: string,
  draftRows: readonly QuickEnvRow[],
): QuickDraftBuild {
  if (directory === ROOT_DIRECTORY) return buildQuickDraftPatch(environment, draftRows);
  const invalid: string[] = [];
  const ordered = new Map<string, string>();
  for (let i = 0; i < draftRows.length; i += 1) {
    const row = draftRows[i]!;
    const name = row.name.trim();
    if (name === "" && row.value === "") continue;
    if (!isValidEnvName(name)) {
      invalid.push(name || "(empty)");
      continue;
    }
    ordered.delete(name);
    ordered.set(name, row.value);
  }
  const target = directoryEnvFilePath(directory);
  const rawFiles = environment.files ?? [];
  const nextFiles: EnvironmentFile[] = [];
  for (let i = 0; i < rawFiles.length; i += 1) {
    const file = rawFiles[i]!;
    if (cleanRelativePath(file.path) !== target) {
      nextFiles.push(file.content !== undefined ? { path: file.path, content: file.content } : { path: file.path });
    }
  }
  const content = formatDotenvMap(ordered);
  if (content) nextFiles.push({ path: target, content });
  const changed = !sameEnvFiles(nextFiles, rawFiles);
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
  const rawFiles = environment.files ?? [];
  const nextFiles: EnvironmentFile[] = [];
  for (let i = 0; i < rawFiles.length; i += 1) {
    const file = rawFiles[i]!;
    const cleaned = cleanRelativePath(file.path);
    if (cleaned !== oldPath && cleaned !== newPath) {
      nextFiles.push(file.content !== undefined ? { path: file.path, content: file.content } : { path: file.path });
    }
  }
  const invalid: string[] = [];
  const merged = new Map<string, string>();
  const destRows = quickRowsForDirectory(environment, newDir);
  for (let i = 0; i < destRows.length; i += 1) {
    const row = destRows[i]!;
    merged.set(row.name, row.value);
  }
  if (activeDraftRows) {
    const ordered = new Map<string, string>();
    for (let i = 0; i < activeDraftRows.length; i += 1) {
      const row = activeDraftRows[i]!;
      const name = row.name.trim();
      if (name === "" && row.value === "") continue;
      if (!isValidEnvName(name)) {
        invalid.push(name || "(empty)");
        continue;
      }
      ordered.delete(name);
      ordered.set(name, row.value);
    }
    for (const [name, value] of ordered) {
      merged.delete(name);
      merged.set(name, value);
    }
  } else {
    const srcRows = quickRowsForDirectory(environment, oldDir);
    for (let i = 0; i < srcRows.length; i += 1) {
      const row = srcRows[i]!;
      merged.delete(row.name);
      merged.set(row.name, row.value);
    }
  }
  const content = formatDotenvMap(merged);
  if (content) nextFiles.push({ path: newPath, content });
  const changed = !sameEnvFiles(nextFiles, rawFiles);
  return { patch: changed ? { files: nextFiles } : {}, hasChanges: changed, invalid, heldSecrets: [] };
}
