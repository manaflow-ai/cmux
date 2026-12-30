/// A new Cloud chat's environment variables (EnvVarsSection.tsx), in two scopes:
///
/// - `folder`: names the chat's local folder sets in `.env` / `.env.local`. The page only ever sees
///   names (`cloud.folderEnv.read`, CmuxNextAgentPane AgentPaneCloudFolderEnv.swift); a pick is sent
///   as `{name, scope: "folder", secretRef: "folder:<file>#<NAME>"}` with no value, and the app reads
///   the value from that file when it delivers it (CmuxNextAccounts CloudChatEnv.swift): a plain one
///   sealed to the chat's machine, a secret into the vault, sent only to its hosts, never on the machine.
/// - `dependency`: the plain variables of another repository's Cloud environment (`cloud.environment.list`,
///   cmux-platform `/v1/cloud-environments`), already stored on the platform; sent with their value and
///   `secretRef: "env:<environment id>"`. That environment's secrets are never variables: the edge
///   routes them by host.
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import type { CloudOptionsState } from "./types";
import { sendableEnvVars } from "./cloudOptionsModel";

export type CloudEnvVar = NonNullable<CloudOptionsState["envVars"]>[number];

/// One name the folder sets, as `cloud.folderEnv.read` answers it. A `secret` goes only to its `hosts` (the vault
/// adds it to requests toward them; the machine gets a placeholder); one with no hosts can't be sent.
export type FolderEnvVariable = { name: string; file: string; secret: boolean; hosts?: string[] };
export type FolderEnvAnswer = { files: string[]; variables: FolderEnvVariable[] };

export const FOLDER_ENV_METHOD = "cloud.folderEnv.read";

type Post = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// The folder's names; a malformed answer reads as no files.
export async function readFolderEnv(post: Post, cwd: string): Promise<FolderEnvAnswer> {
  const answer = (await post(FOLDER_ENV_METHOD, { cwd })) as Partial<FolderEnvAnswer> | null | undefined;
  const files: string[] = [];
  if (Array.isArray(answer?.files)) {
    for (let i = 0; i < answer.files.length; i += 1) {
      const file = answer.files[i];
      if (typeof file === "string") files.push(file);
    }
  }
  const variables: FolderEnvVariable[] = [];
  if (Array.isArray(answer?.variables)) {
    for (let i = 0; i < answer.variables.length; i += 1) {
      const v = answer.variables[i] as FolderEnvVariable | null | undefined;
      if (!v || typeof v.name !== "string" || typeof v.file !== "string" || typeof v.secret !== "boolean") continue;
      const hosts: string[] = [];
      if (Array.isArray(v.hosts)) {
        for (let h = 0; h < v.hosts.length; h += 1) {
          const host = v.hosts[h];
          if (typeof host === "string") hosts.push(host);
        }
      }
      variables.push({ ...v, hosts });
    }
  }
  return { files, variables };
}

export const folderRef = (file: string, name: string) => `folder:${file}#${name}`;
export const dependencyRef = (environment: string) => `env:${environment}`;

/// Mirrors cmux-platform `Secrets.ts` `keyShapedName`: credential-shaped names belong in a Saved Cloud
/// Environment's Vault secrets (with host pins), never in plaintext on the VM's disk.
const SECRET_ENV_NAME = /(^|_)(API_KEY|APIKEY|TOKEN|SECRET|SECRET_KEY|ACCESS_KEY|PRIVATE_KEY|PASSWORD|PASSWD)$/i;

export function isSecretEnvName(name: string): boolean {
  return SECRET_ENV_NAME.test(name.trim());
}

export function isFolderSecret(variable: Pick<FolderEnvVariable, "name" | "secret">): boolean {
  return variable.secret || isSecretEnvName(variable.name);
}

/// Whether `name` is picked from the folder.
export function folderPicked(vars: readonly CloudEnvVar[] | undefined, name: string): boolean {
  if (!vars) return false;
  for (let i = 0; i < vars.length; i += 1) {
    const v = vars[i]!;
    if (v.scope === "folder" && v.name === name) return true;
  }
  return false;
}

/// `vars` with the folder's `variable` picked or not. A secret-shaped one is picked only with a host the vault sends
/// it to (the app grants it there, never as a value on the machine); one with no host never is.
export function withFolder(
  vars: readonly CloudEnvVar[] | undefined,
  variable: FolderEnvVariable,
  on: boolean,
): CloudEnvVar[] {
  const rest: CloudEnvVar[] = [];
  if (vars) {
    for (let i = 0; i < vars.length; i += 1) {
      const v = vars[i]!;
      if (!(v.scope === "folder" && v.name === variable.name)) rest.push(v);
    }
  }
  if (!on || !folderSendable(variable)) return rest;
  const entry: CloudEnvVar = {
    name: variable.name,
    scope: "folder",
    secretRef: folderRef(variable.file, variable.name),
  };
  // Kept with the pick: a start with no vault must leave a secret out, whatever its name looks like.
  if (isFolderSecret(variable)) entry.secret = true;
  rest.push(entry);
  return rest;
}

/// Whether `variable` can reach a Cloud machine: a plain value, or a secret with a host to send it to.
export function folderSendable(variable: FolderEnvVariable): boolean {
  return !isFolderSecret(variable) || (variable.hosts?.length ?? 0) > 0;
}

/// `vars` with every one of the folder's sendable `variables` picked, or none of them.
export function withAllFolder(
  vars: readonly CloudEnvVar[] | undefined,
  variables: readonly FolderEnvVariable[],
  on: boolean,
): CloudEnvVar[] {
  if (variables.length === 0) return vars ? vars.slice() : [];
  const seen = new Set<string>();
  const latestByName = on ? new Map<string, FolderEnvVariable>() : undefined;
  for (let i = 0; i < variables.length; i += 1) {
    const variable = variables[i]!;
    seen.add(variable.name);
    if (latestByName) {
      latestByName.delete(variable.name);
      latestByName.set(variable.name, variable);
    }
  }
  const out: CloudEnvVar[] = [];
  if (vars) {
    for (let i = 0; i < vars.length; i += 1) {
      const entry = vars[i]!;
      if (!(entry.scope === "folder" && seen.has(entry.name))) out.push(entry);
    }
  }
  if (latestByName) {
    for (const variable of latestByName.values()) {
      if (!folderSendable(variable)) continue;
      const entry: CloudEnvVar = {
        name: variable.name,
        scope: "folder",
        secretRef: folderRef(variable.file, variable.name),
      };
      if (isFolderSecret(variable)) entry.secret = true;
      out.push(entry);
    }
  }
  return out;
}

/// The environments that can be a dependency: any but the one the chat itself starts from, with at least
/// one plain variable.
export function dependencyEnvironments(
  environments: readonly CloudEnvironment[],
  own: string | undefined,
): CloudEnvironment[] {
  const out: CloudEnvironment[] = [];
  for (let i = 0; i < environments.length; i += 1) {
    const environment = environments[i]!;
    if (environment.id !== own && environment.env_vars.length > 0) out.push(environment);
  }
  return out;
}

/// Whether environment `id`'s variables are attached.
export function dependencyPicked(vars: readonly CloudEnvVar[] | undefined, id: string): boolean {
  if (!vars || vars.length === 0) return false;
  const ref = dependencyRef(id);
  for (let i = 0; i < vars.length; i += 1) {
    const v = vars[i]!;
    if (v.scope === "dependency" && v.secretRef === ref) return true;
  }
  return false;
}

/// `vars` with `environment`'s plain variables attached or not. Another attached environment that sets the
/// same name gives way to this one (the last attached wins, as the app delivers them in order).
export function withDependency(
  vars: readonly CloudEnvVar[] | undefined,
  environment: CloudEnvironment,
  on: boolean,
): CloudEnvVar[] {
  const ref = dependencyRef(environment.id);
  let names: Set<string> | undefined;
  if (on && environment.env_vars.length > 0) {
    names = new Set<string>();
    for (let i = 0; i < environment.env_vars.length; i += 1) names.add(environment.env_vars[i]!.name);
  }
  const out: CloudEnvVar[] = [];
  if (vars) {
    for (let i = 0; i < vars.length; i += 1) {
      const entry = vars[i]!;
      if (entry.scope === "dependency" && (entry.secretRef === ref || (names !== undefined && names.has(entry.name)))) {
        continue;
      }
      out.push(entry);
    }
  }
  if (!on) return out;
  for (let i = 0; i < environment.env_vars.length; i += 1) {
    const v = environment.env_vars[i]!;
    out.push({
      name: v.name,
      value: v.value,
      scope: "dependency",
      secretRef: ref,
    });
  }
  return out;
}

/// What `cloud.startChat` sends as `envVars` (cloudOptionsModel.ts `sendableEnvVars`, the one sanitizer):
/// folder entries never with a value; none when nothing is picked.
export function envVarsForStart(vars: readonly CloudEnvVar[] | undefined): CloudEnvVar[] | undefined {
  const kept = sendableEnvVars(vars);
  return kept.length > 0 ? kept : undefined;
}
