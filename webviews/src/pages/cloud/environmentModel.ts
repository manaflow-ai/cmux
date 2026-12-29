/** The platform's cloud-environment schema; secret values appear only in PATCH drafts. */
export type EnvironmentVariable = { name: string; value: string };
export type EnvironmentFile = { path: string; content?: string; bytes?: number };
export type CloudEnvironment = {
  id: string;
  scope: "personal" | "team";
  team_name?: string;
  name: string;
  is_default: boolean;
  repo?: string | null;
  ref?: string | null;
  setup_script: string | null;
  env_vars: EnvironmentVariable[];
  secrets: EnvironmentSecret[];
  files?: EnvironmentFile[];
  network: { mode: "full" | "limited"; package_managers: boolean; domains: string[] };
  created_at: string;
  updated_at: string;
  updated_by: string;
  /** The service stores each secret's `hosts` and `header` (cmux-platform#1008). Proposed: the platform does
   *  not answer it yet, so until it does a secret that already has hosts is the only proof (see
   *  `secretRoutesSupported`). */
  secret_routes?: boolean;
};
/** The header a secret with `hosts` goes in; `format` holds `{value}`, which the edge replaces with the value. */
export type SecretHeader = { name: string; format: string };
/** A stored secret as GET answers it: never a value. `hosts` and `header` are its delivery targets (the
 *  vault's edge grants). Every secret needs a host: its value never reaches the machine, so one stored
 *  without hosts (from before) loads as invalid until it gets one. Older platforms omit both. */
export type EnvironmentSecret = { name: string; updated_at: string; hosts?: string[]; header?: SecretHeader };
/** A `set_secrets` entry. It always states where the secret goes in full: no `header` is the default, never
 *  "unchanged", and `hosts` is left out only on a service that does not keep routes (the editor refuses a
 *  secret without hosts everywhere else). Only `value` may be left out, which keeps an existing secret's
 *  sealed value and changes where it goes. */
export type SecretWrite = { name: string; value?: string; hosts?: string[]; header?: SecretHeader };
/** A variable row being edited. `id` is the editor's own key for the row (`rowId`), so per-row state stays with
 *  its row when a row above is removed; it never goes to the platform (`environmentPatch` leaves it out). */
export type VariableDraft = EnvironmentVariable & { id?: string };
/** A secret row being edited. `hosts` is the field's text as typed; `header` absent means the default. */
export type SecretDraft = VariableDraft & { hosts?: string; header?: SecretHeader };
export type EnvironmentPatch = Partial<
  Pick<CloudEnvironment, "name" | "repo" | "ref" | "setup_script" | "env_vars" | "files" | "network">
> & {
  set_secrets?: SecretWrite[];
  remove_secrets?: string[];
};
export type EnvironmentSection = "overview" | "network" | "secrets" | "script" | "variables";
/** `create`: make a new environment by that name first (the composer's New environment…), then edit
 *  it; `onCreated` hears it once it exists. */
export type EnvironmentOpen = {
  environmentId?: string;
  repo?: string;
  ref?: string;
  section?: EnvironmentSection;
  create?: { name: string };
  onCreated?(environment: CloudEnvironment): void;
};
export type EnvironmentDraft = {
  name: string;
  repo: string | null;
  ref: string | null;
  script: string | null;
  variables: VariableDraft[];
  secrets: SecretDraft[];
  files?: EnvironmentFile[];
  network: CloudEnvironment["network"];
};
export const SETUP_SCRIPT_BYTES = 64 * 1024;

function utf8ByteLength(text: string): number {
  let bytes = 0;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code <= 0x7f) {
      bytes += 1;
    } else if (code <= 0x7ff) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

export const scriptFits = (script: string): boolean => {
  if (script.length > SETUP_SCRIPT_BYTES) return false;
  if (script.length * 3 <= SETUP_SCRIPT_BYTES) return true;
  return utf8ByteLength(script) <= SETUP_SCRIPT_BYTES;
};

export const SECRET_HOSTS_MAX = 8;
export const DEFAULT_SECRET_HEADER: SecretHeader = { name: "authorization", format: "Bearer {value}" };
// An exact host name: lowercase labels with at least one dot; no scheme, port, path or wildcard.
const HOST = /^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/;
// The platform's rules (cmux-platform#1008, src/api/CloudEnvironments.ts): a lowercase header name (an RFC 9110
// token; the editor folds case before checking), a format of at most 256 characters holding {value}, and never
// a header that frames or routes the request itself.
const HEADER_NAME = /^[a-z0-9!#$%&'*+.^_`|~-]{1,64}$/;
export const RESERVED_SECRET_HEADERS = new Set([
  "host",
  "content-length",
  "transfer-encoding",
  "connection",
  "upgrade",
]);

const HOST_SPLIT = /[\s,]+/;
const ENV_VAR_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/** The host field's names: split on commas and spaces, lowercased (host names ignore case), deduplicated. */
export function secretHosts(text: string | undefined): string[] {
  if (!text) return [];
  const parts = text.split(HOST_SPLIT);
  const out: string[] = [];
  let seen: Set<string> | undefined;
  for (let i = 0; i < parts.length; i += 1) {
    const raw = parts[i]!;
    if (!raw) continue;
    const host = raw.toLowerCase();
    if (seen) {
      if (seen.has(host)) continue;
      seen.add(host);
      out.push(host);
    } else {
      if (out.includes(host)) continue;
      out.push(host);
      if (out.length > SECRET_HOSTS_MAX) seen = new Set(out);
    }
  }
  return out;
}
export function hostsValid(text: string | undefined): boolean {
  const hosts = secretHosts(text);
  return hosts.length <= SECRET_HOSTS_MAX && hosts.every((host) => HOST.test(host));
}
/** Why a header can't be used: `header` for a bad name or format, `route` for a header the request itself needs. */
export function headerIssue(header: SecretHeader | undefined): "header" | "route" | undefined {
  if (!header) return;
  const name = header.name.toLowerCase();
  if (!HEADER_NAME.test(name)) return "header";
  if (RESERVED_SECRET_HEADERS.has(name)) return "route";
  if (header.format.length > 256 || !header.format.includes("{value}") || !headerText(header.format)) return "header";
}
/** A value or format that goes into a request header: printable ASCII, spaces and tabs (no line break, control
 *  or non-ASCII character), as the platform requires (`cloud_environment.invalid_value`). */
export const headerText = (text: string) => /^[\x20-\x7e\t]*$/.test(text);
/** A secret stored without hosts (from before every secret needed one) getting its first hosts: the platform
 *  needs its value again, because a value-less entry only moves a secret that already has hosts. */
export function secretNeedsValue(row: SecretDraft, stored: EnvironmentSecret | undefined): boolean {
  return !row.value && stored !== undefined && !stored.hosts?.length && secretHosts(row.hosts).length > 0;
}
/** Where a secret row goes, as the platform stores it. A row without hosts states nothing: the editor refuses
 *  it before Save wherever the service keeps routes (`validateEnvironment`). */
export function secretDelivery(row: Pick<SecretDraft, "hosts" | "header">): Pick<SecretWrite, "hosts" | "header"> {
  const hosts = secretHosts(row.hosts);
  if (!hosts.length) return {};
  const header = row.header && { name: row.header.name.toLowerCase(), format: row.header.format };
  const custom =
    header && (header.name !== DEFAULT_SECRET_HEADER.name || header.format !== DEFAULT_SECRET_HEADER.format);
  return custom ? { hosts, header } : { hosts };
}
/** True when an existing secret's hosts or header differ from what the platform has: saving sends a
 *  `set_secrets` entry without a value, which keeps the sealed value and changes only where it goes. */
function sameStringArray(a: readonly string[] | undefined, b: readonly string[] | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function sameSecretHeader(a: SecretHeader | undefined, b: SecretHeader | undefined): boolean {
  return a === b || (!!a && !!b && a.name === b.name && a.format === b.format);
}

function sameEnvVars(draft: readonly VariableDraft[], stored: readonly EnvironmentVariable[]): boolean {
  if (draft.length !== stored.length) return false;
  for (let i = 0; i < draft.length; i += 1) {
    if (draft[i]!.name !== stored[i]!.name || draft[i]!.value !== stored[i]!.value) return false;
  }
  return true;
}

function sameEnvFiles(draft: readonly EnvironmentFile[], stored: readonly EnvironmentFile[]): boolean {
  if (draft.length !== stored.length) return false;
  for (let i = 0; i < draft.length; i += 1) {
    if (draft[i]!.path !== stored[i]!.path || draft[i]!.content !== stored[i]!.content) return false;
  }
  return true;
}

function sameNetwork(a: CloudEnvironment["network"], b: CloudEnvironment["network"]): boolean {
  return a.mode === b.mode && a.package_managers === b.package_managers && sameStringArray(a.domains, b.domains);
}

export function secretDeliveryChanged(row: SecretDraft, stored: EnvironmentSecret): boolean {
  const next = secretDelivery(row);
  const prev = secretDelivery({ hosts: stored.hosts?.join(", "), header: stored.header });
  return !sameStringArray(next.hosts, prev.hosts) || !sameSecretHeader(next.header, prev.header);
}

/** The environment as the editor keeps it: each secret's name, time and delivery only, so a value a server
 *  or bridge sends by mistake is dropped on arrival, never held or drawn. */
export function storedEnvironment(environment: CloudEnvironment): CloudEnvironment {
  return {
    ...environment,
    secrets: environment.secrets.map(({ name, updated_at, hosts, header }) => ({
      name,
      updated_at,
      ...(hosts ? { hosts: [...hosts] } : {}),
      ...(header ? { header: { name: header.name, format: header.format } } : {}),
    })),
  };
}

/** Whether this Cloud service keeps where a secret is sent. A service without it drops `hosts` and `header` and
 *  saves the value as a plain variable, so the editor offers delivery only on proof: the reply declares
 *  `secret_routes`, or a stored secret already has hosts. An empty field proves nothing. */
export function secretRoutesSupported(environment: CloudEnvironment): boolean {
  return environment.secret_routes === true || environment.secrets.some((secret) => (secret.hosts?.length ?? 0) > 0);
}
function normalizedRouteHosts(hosts: readonly string[] | undefined): string[] {
  if (!hosts?.length) return [];
  const out: string[] = [];
  let seen: Set<string> | undefined;
  for (let i = 0; i < hosts.length; i += 1) {
    const raw = hosts[i]!;
    if (!raw) continue;
    const parts = raw.split(HOST_SPLIT);
    for (let j = 0; j < parts.length; j += 1) {
      const token = parts[j]!;
      if (!token) continue;
      const host = token.toLowerCase();
      if (seen) {
        if (seen.has(host)) continue;
        seen.add(host);
        out.push(host);
      } else {
        if (out.includes(host)) continue;
        out.push(host);
        if (out.length > SECRET_HOSTS_MAX) seen = new Set(out);
      }
    }
  }
  if (out.length > 1) out.sort();
  return out;
}

function normalizedRouteHeader(header: SecretHeader | undefined): SecretHeader | undefined {
  if (!header) return undefined;
  const name = header.name.toLowerCase();
  if (name === DEFAULT_SECRET_HEADER.name && header.format === DEFAULT_SECRET_HEADER.format) return undefined;
  return { name, format: header.format };
}

function sameRoute(a: Pick<SecretWrite, "hosts" | "header">, b: Pick<SecretWrite, "hosts" | "header">): boolean {
  const hostsA = normalizedRouteHosts(a.hosts);
  const hostsB = normalizedRouteHosts(b.hosts);
  if (hostsA.length === 0 && hostsB.length === 0) return true;
  if (!sameStringArray(hostsA, hostsB)) return false;
  return sameSecretHeader(normalizedRouteHeader(a.header), normalizedRouteHeader(b.header));
}

/** The secrets a save sent to hosts that the reply did not keep there: each one is now a plain variable. */
export function droppedRoutes(patch: EnvironmentPatch, reply: CloudEnvironment): string[] {
  const writes = patch.set_secrets;
  if (!writes?.length) return [];
  const byName = new Map<string, EnvironmentSecret>();
  for (let i = 0; i < reply.secrets.length; i += 1) {
    const secret = reply.secrets[i]!;
    if (!byName.has(secret.name)) byName.set(secret.name, secret);
  }
  const dropped: string[] = [];
  for (let i = 0; i < writes.length; i += 1) {
    const entry = writes[i]!;
    if (!entry.hosts?.length) continue;
    const kept = byName.get(entry.name);
    if (!kept || !sameRoute(kept, entry)) dropped.push(entry.name);
  }
  return dropped;
}

let rows = 0;
/** A new row's id: unique in this page, client-side only. */
export const rowId = () => `row-${++rows}`;
/** Gives every row an id. A row without one takes the id of the row at its place in `previous` (an edit that
 *  restates the list keeps each row's state), or a new one. */
export function withRowIds<Row extends { id?: string }>(next: Row[], previous: readonly { id?: string }[] = []): Row[] {
  let missing = false;
  for (let i = 0; i < next.length; i += 1) {
    if (!next[i]!.id) {
      missing = true;
      break;
    }
  }
  if (!missing) return next.slice();
  const taken = new Set<string>();
  for (let i = 0; i < next.length; i += 1) {
    const id = next[i]!.id;
    if (id) taken.add(id);
  }
  const out: Row[] = [];
  for (let at = 0; at < next.length; at += 1) {
    const row = next[at]!;
    if (row.id) {
      out.push(row);
    } else {
      const kept = previous[at]?.id;
      out.push({ ...row, id: kept && !taken.has(kept) ? kept : rowId() });
    }
  }
  return out;
}

export function environmentDraft(environment: CloudEnvironment): EnvironmentDraft {
  return {
    name: environment.name,
    repo: environment.repo ?? null,
    ref: environment.repo ? (environment.ref ?? null) : null,
    script: environment.setup_script,
    variables: environment.env_vars.map(({ name, value }) => ({ id: rowId(), name, value })),
    // Only names and delivery targets: a value is never read from the server, even one sent by mistake.
    secrets: environment.secrets.map(({ name, hosts, header }) => ({
      id: rowId(),
      name,
      value: "",
      ...(hosts?.length ? { hosts: hosts.join(", ") } : {}),
      ...(hosts?.length && header ? { header: { name: header.name, format: header.format } } : {}),
    })),
    ...(environment.files
      ? {
          files: environment.files.map((file) => ({
            path: file.path,
            ...(file.content !== undefined ? { content: file.content } : {}),
          })),
        }
      : {}),
    network: { ...environment.network, domains: [...environment.network.domains] },
  };
}

/** The first thing that stops Save. `routes` is whether the service keeps where secrets go
 *  (`secretRoutesSupported`): there every secret needs a host, because its value goes only to its hosts
 *  through a vault edge grant and never to the machine. */
function validUniqueNames(rows: readonly { name: string }[]): boolean {
  const seen = new Set<string>();
  for (let i = 0; i < rows.length; i += 1) {
    const name = rows[i]!.name;
    if (seen.has(name) || !ENV_VAR_NAME.test(name)) return false;
    seen.add(name);
  }
  return true;
}

export function validateEnvironment(
  draft: EnvironmentDraft,
  { routes = false }: { routes?: boolean } = {},
): "name" | "names" | "script" | "hosts" | "hostless" | "value" | "header" | "route" | undefined {
  if (!draft.name.trim()) return "name";
  if (draft.script !== null && !scriptFits(draft.script)) return "script";
  if (!validUniqueNames(draft.variables) || !validUniqueNames(draft.secrets)) return "names";
  let hostless = false;
  let detailIssue: "value" | "header" | "route" | undefined;
  for (let i = 0; i < draft.secrets.length; i += 1) {
    const row = draft.secrets[i]!;
    const hosts = secretHosts(row.hosts);
    if (hosts.length > SECRET_HOSTS_MAX) return "hosts";
    for (let j = 0; j < hosts.length; j += 1) {
      if (!HOST.test(hosts[j]!)) return "hosts";
    }
    if (hosts.length === 0) {
      if (routes) hostless = true;
      continue;
    }
    if (!detailIssue) {
      if (!headerText(row.value)) detailIssue = "value";
      else detailIssue = headerIssue(row.header);
    }
  }
  if (hostless) return "hostless";
  return detailIssue;
}

/** Send only changed fields, so viewing an auto-derived script does not pin it as a custom script. */
export function environmentPatch(original: CloudEnvironment, draft: EnvironmentDraft): EnvironmentPatch {
  const patch: EnvironmentPatch = {};
  if (!original.is_default && draft.name.trim() !== original.name) patch.name = draft.name.trim();
  const nextRepo = draft.repo?.trim() || null;
  const prevRepo = original.repo?.trim() || null;
  if (nextRepo !== prevRepo) patch.repo = nextRepo;
  const nextRef = nextRepo ? draft.ref?.trim() || null : null;
  const prevRef = prevRepo ? original.ref?.trim() || null : null;
  if (nextRef !== prevRef) patch.ref = nextRef;
  if (draft.script !== original.setup_script) patch.setup_script = draft.script;
  // Rows' ids are the editor's own: never compared, never sent.
  if (!sameEnvVars(draft.variables, original.env_vars)) {
    const envVars: EnvironmentVariable[] = [];
    for (let i = 0; i < draft.variables.length; i += 1) {
      const row = draft.variables[i]!;
      envVars.push({ name: row.name, value: row.value });
    }
    patch.env_vars = envVars;
  }
  if (draft.files !== undefined && !sameEnvFiles(draft.files, original.files ?? [])) {
    const files: EnvironmentFile[] = [];
    for (let i = 0; i < draft.files.length; i += 1) {
      const file = draft.files[i]!;
      files.push(file.content !== undefined ? { path: file.path, content: file.content } : { path: file.path });
    }
    patch.files = files;
  }
  const seenDomains = new Set<string>();
  const domains: string[] = [];
  for (let i = 0; i < draft.network.domains.length; i += 1) {
    const trimmed = draft.network.domains[i]!.trim();
    if (trimmed && !seenDomains.has(trimmed)) {
      seenDomains.add(trimmed);
      domains.push(trimmed);
    }
  }
  const network = {
    ...draft.network,
    domains,
  };
  if (!sameNetwork(network, original.network)) patch.network = network;
  // An entry only for a secret whose value, hosts or header changed; each states its delivery in full.
  const storedSecrets = new Map<string, EnvironmentSecret>();
  for (let i = 0; i < original.secrets.length; i += 1) {
    const secret = original.secrets[i]!;
    if (!storedSecrets.has(secret.name)) storedSecrets.set(secret.name, secret);
  }
  const draftSecretNames = new Set<string>();
  const set: SecretWrite[] = [];
  for (let i = 0; i < draft.secrets.length; i += 1) {
    const row = draft.secrets[i]!;
    draftSecretNames.add(row.name);
    if (row.value !== "") {
      set.push({ name: row.name, value: row.value, ...secretDelivery(row) });
      continue;
    }
    const stored = storedSecrets.get(row.name);
    if (stored === undefined) continue;
    const nextDelivery = secretDelivery(row);
    const prevDelivery = secretDelivery({ hosts: stored.hosts?.join(", "), header: stored.header });
    if (
      !sameStringArray(nextDelivery.hosts, prevDelivery.hosts) ||
      !sameSecretHeader(nextDelivery.header, prevDelivery.header)
    ) {
      set.push({ name: row.name, ...nextDelivery });
    }
  }
  const remove: string[] = [];
  for (let i = 0; i < original.secrets.length; i += 1) {
    const row = original.secrets[i]!;
    if (!draftSecretNames.has(row.name)) remove.push(row.name);
  }
  if (set.length) patch.set_secrets = set;
  if (remove.length) patch.remove_secrets = remove;
  return patch;
}

export interface EnvironmentClient {
  list(): Promise<CloudEnvironment[]>;
  get(id: string): Promise<CloudEnvironment>;
  update(id: string, patch: EnvironmentPatch): Promise<CloudEnvironment>;
  derive(options: { repo: string; ref?: string; environment: string }): Promise<{ setup: { script: string } }>;
  /** A new environment (`POST /v1/cloud-environments`); its setup is derived until one is written. */
  create?(environment: { name: string; setup_script: null }): Promise<CloudEnvironment>;
}
