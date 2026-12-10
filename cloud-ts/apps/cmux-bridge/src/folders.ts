import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { CloudClient } from "@cloud-ts/client";
import { newId } from "@cloud-ts/protocol";
import type { FolderStart } from "@cloud-ts/protocol/ext/folder";
import { FolderError, isProjectFolder, prepareFolder, sendFolder } from "../../../packages/client/src/folder.ts";
import { MoveError } from "../../../packages/client/src/move-git.ts";
import { type ProjectionServer, serveProjections } from "../../../packages/client/src/projection.ts";
import { type AccountAuth, accountAuth, isBackendTeam } from "./auth.ts";

// The chat's folder on this computer, brought to the machine as the thread's working folder
// (packages/client/src/folder.ts). What goes is decided before the thread is asked for; the
// pack streams up while the control plane places the machine.
//
// A folder over the copy's caps is not refused: it is projected (packages/client/src/projection.ts).
// Nothing of it is sent up front; the machine shows it and this bridge answers for each
// directory and file as the agent reads them, for as long as a bridge of this computer runs.
// Every folder is projected by default where the backend's machines can link one (its `folderLink` capability;
// `CMUX_CLOUD_V2_PROJECTION=always` forces it), small ones too: nothing is copied, the folder is linked and stays
// the computer's, as Cloud v1 did. `copy` copies a folder under the caps and projects
// only a bigger one; `off` copies and refuses a bigger one in words.
//
// A projected folder is live: this computer watches it and tells the machine which directories changed,
// so a file made, edited, renamed or deleted here shows there within a few seconds. A copied folder is
// the folder as it was at the start; what changes here afterwards does not reach the machine.

/** Whether chats started in `cwd` bring it along. `CMUX_CLOUD_V2_FOLDERS=off` names the GitHub remote to clone instead. */
export function bringsFolder(cwd: string | undefined, env: Record<string, string | undefined>): cwd is string {
  return env.CMUX_CLOUD_V2_FOLDERS !== "off" && isProjectFolder(cwd);
}

// ---- projected folders this computer serves ----

/** How long a projected folder is served after its chat started (its machine does not live longer). */
const SERVE_FOR_MS = 14 * 24 * 3600_000;
type ProjectionDeployment = { baseUrl: string; space?: string };
export type ProjectionScope = ProjectionDeployment & { team: string };
type ServedFolder = { cwd: string; at: number } & Partial<ProjectionScope>;
type Served = Record<string, ServedFolder>;
const registryPath = (statePath: string) => join(dirname(statePath), "cloud-v2-projections.json");

function readServed(statePath: string): Served {
  try {
    const p = registryPath(statePath);
    if (existsSync(p)) return JSON.parse(readFileSync(p, "utf8")) as Served;
  } catch {}
  return {};
}

function remember(statePath: string, id: string, cwd: string, scope: ProjectionScope | undefined) {
  const now = Date.now();
  const all = Object.fromEntries(Object.entries(readServed(statePath)).filter(([, v]) => now - v.at < SERVE_FOR_MS));
  all[id] = { cwd, at: now, ...scope };
  const p = registryPath(statePath);
  mkdirSync(dirname(p), { recursive: true });
  const tmp = `${p}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(all), { mode: 0o600 });
  renameSync(tmp, p);
}

const servers = new WeakMap<CloudClient, ProjectionServer>();
function serving(client: CloudClient, log: (line: string) => void): ProjectionServer {
  let server = servers.get(client);
  if (!server) {
    server = serveProjections(client, { log, trace: Boolean(process.env.CMUX_CLOUD_V2_PROJECTION_TRACE) });
    servers.set(client, server);
  }
  return server;
}

export function stopProjections(client: CloudClient) {
  servers.get(client)?.stop();
  servers.delete(client);
}

/**
 * Serve again the projected folders of chats started earlier (by this bridge process or
 * another): a bridge that restarted, or one cmux started for another chat, answers for them too.
 */
export function resumeProjections(client: CloudClient, statePath: string, log: (line: string) => void, scope?: ProjectionScope) {
  const now = Date.now();
  for (const [id, v] of Object.entries(readServed(statePath))) {
    if (now - v.at >= SERVE_FOR_MS || v.team !== scope?.team) continue;
    if (scope && !sameDeployment(v, scope)) continue;
    resumeProjection(client, id, v.cwd, log);
  }
}

function sameDeployment(a: Partial<ProjectionDeployment>, b: ProjectionDeployment): boolean {
  return a.baseUrl === b.baseUrl && a.space === b.space;
}

function resumeProjection(client: CloudClient, id: string, cwd: string, log: (line: string) => void) {
  if (servers.get(client)?.has(id)) return;
  try {
    serving(client, log).add(id, cwd);
  } catch (e) {
    log(`projected folder ${cwd}: ${(e as Error).message}`);
  }
}

/** Keeps folders available after the short-lived chat bridges that registered them exit. */
export function serveRegisteredProjections(
  client: CloudClient,
  statePath: string,
  deployment: ProjectionDeployment,
  tokenCommand: string[] | undefined,
  log: (line: string) => void,
) {
  const scoped = new Map<string, { auth: AccountAuth; client: CloudClient }>();
  let closed = false;
  let refreshing = false;

  return {
    async refresh() {
      if (closed || refreshing) return;
      refreshing = true;
      try {
        const now = Date.now();
        const byTeam = new Map<string, [string, ServedFolder][]>();
        for (const [id, folder] of Object.entries(readServed(statePath))) {
          if (now - folder.at >= SERVE_FOR_MS) continue;
          const { team } = folder;
          if (team === undefined) {
            resumeProjection(client, id, folder.cwd, log);
            continue;
          }
          if (!tokenCommand || !isBackendTeam(team) || !sameDeployment(folder, deployment)) continue;
          const group = byTeam.get(team) ?? [];
          group.push([id, folder]);
          byTeam.set(team, group);
        }
        for (const [team, account] of scoped) {
          if (byTeam.has(team)) continue;
          account.auth.close();
          stopProjections(account.client);
          scoped.delete(team);
        }
        await Promise.all([...byTeam].map(async ([team, folders]) => {
          let account = scoped.get(team);
          if (!account) {
            const opts = { baseUrl: deployment.baseUrl, space: deployment.space };
            account = { auth: accountAuth(opts, tokenCommand, { team }), client: new CloudClient(opts) };
            scoped.set(team, account);
          }
          if (!(await account.auth.ready(0))) {
            stopProjections(account.client);
            return;
          }
          if (closed) return;
          for (const [id, folder] of folders) resumeProjection(account.client, id, folder.cwd, log);
        }));
      } finally {
        refreshing = false;
      }
    },
    close() {
      closed = true;
      stopProjections(client);
      for (const account of scoped.values()) {
        account.auth.close();
        stopProjections(account.client);
      }
      scoped.clear();
    },
  };
}

/**
 * Whether a folder the copy cannot take is projected instead of refused: one over the caps, and one
 * whose git state has no snapshot (a merge in progress, objects missing, a name git cannot carry).
 * The projection reads the files as they are on disk and needs nothing of git, so the chat starts.
 */
export function projectsInstead(e: unknown): boolean {
  if (e instanceof FolderError) return e.code === "too_big";
  return e instanceof MoveError && (e.code === "unmerged" || e.code === "missing_objects" || e.code === "git_failed" || e.code === "no_commits");
}

/** Whether the backend's machines link folders, asked once per client; an old backend or a failed ask says no. */
const linkAnswers = new WeakMap<CloudClient, Promise<boolean>>();
function linksFolders(client: CloudClient): Promise<boolean> {
  let answer = linkAnswers.get(client);
  if (!answer) {
    answer = client
      .call<{ features?: Record<string, unknown> }>("GET", "/v1/capabilities")
      .then((c) => c.features?.folderLink === true)
      .catch(() => false);
    linkAnswers.set(client, answer);
    // A failed ask is asked again at the next start.
    void answer.then((yes) => { if (!yes) linkAnswers.delete(client); });
  }
  return answer;
}

/** Prepare `cwd`; the field for the start, and `send` to call once the thread exists. */
export async function folderStart(
  client: CloudClient,
  cwd: string,
  log: (line: string) => void,
  o: { statePath?: string; env?: Record<string, string | undefined>; scope?: ProjectionScope } = {},
): Promise<{ field: FolderStart; send(): Promise<void>; discard(): void }> {
  const t0 = performance.now();
  // `always`: every folder is linked, never copied: the machine reads it from here as it goes, and what changes here shows there.
  // That is the default, as Cloud v1 linked every folder: a copy is the folder as it was at the start and goes stale.
  // `copy` copies a folder small enough and links only one over the copy's caps; `off` copies and refuses a big one.
  // Only where the machines can mount one (the backend's `folderLink` capability); elsewhere a small folder is copied.
  const mode = (o.env ?? process.env).CMUX_CLOUD_V2_PROJECTION || ((await linksFolders(client)) ? "always" : "copy");
  if (mode !== "copy" && mode !== "off") {
    log(`folder ${cwd}: projected (linked; ${mode})`);
    return projectedStart(client, cwd, log, o, 0, "asked for");
  }
  let prepared: Awaited<ReturnType<typeof prepareFolder>>;
  try {
    prepared = await prepareFolder(cwd);
  } catch (e) {
    if (!projectsInstead(e) || (o.env ?? process.env).CMUX_CLOUD_V2_PROJECTION === "off") throw e;
    log(`folder ${cwd}: not copied (${(e as Error).message}); projected instead`);
    return projectedStart(client, cwd, log, o, Math.round(performance.now() - t0));
  }
  const prepMs = Math.round(performance.now() - t0);
  const field: FolderStart = { id: newId("fd"), name: prepared.name };
  // A start that never asked for its thread (the request failed) leaves no scratch behind.
  const unused = setTimeout(() => prepared.discard?.(), 5 * 60_000);
  (unused as { unref?: () => void }).unref?.();
  return {
    field,
    // A start that was refused after the folder was read (the plan, a stop) leaves no scratch behind.
    discard() {
      clearTimeout(unused);
      prepared.discard?.();
    },
    send() {
      clearTimeout(unused);
      return sendFolder(client, field.id, prepared).then(
        (r) =>
          log(
            `folder ${prepared.name}: ${prepared.kind}, ${prepared.files} files, ${r.manifest.payload.size} bytes packed; ` +
              `prepared in ${prepMs} ms, packed and sent in ${r.packMs} ms${prepared.skipped.length ? `; left here: ${prepared.skipped.join(", ")}` : ""}`,
          ),
        (e) => log(`folder ${prepared.name}: ${(e as Error).message}`),
      );
    },
  };
}

/** A folder over the caps: served from here as the machine reads it. */
function projectedStart(client: CloudClient, cwd: string, log: (line: string) => void, o: { statePath?: string; scope?: ProjectionScope }, measuredMs: number, why = `over the copy's caps (found in ${measuredMs} ms)`) {
  const id = newId("fd");
  const src = serving(client, log).add(id, cwd);
  if (o.statePath) remember(o.statePath, id, src.root, o.scope);
  const projection = src.projection();
  const field: FolderStart = { id, name: src.name, projected: true, projection };
  return {
    field,
    // Nothing was copied: a folder served for a start that never came is asked for by no machine.
    discard() {},
    send() {
      const url = `/v1/folders/${encodeURIComponent(id)}`;
      return client.call("POST", url, { projection }).then(
        () => {
          // Said when the folder was added, before the control plane knew of its start: said again now that it does.
          serving(client, log).announce();
          log(`folder ${src.name}: ${why}, projected: the machine reads it from here as it goes`);
        },
        (e) => log(`folder ${src.name}: ${(e as Error).message}`),
      );
    },
  };
}
