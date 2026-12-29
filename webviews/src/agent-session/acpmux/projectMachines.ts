import type { Project } from "./ProjectChooser";

/// A chooser row's key: the folder's path, and its machine's id before it for another machine's folder.
export const rowKey = (project: Project) => (project.peer ? `${project.peer}\u0000${project.cwd}` : project.cwd);

/// The chooser's folders with each machine's together: this Mac's first when it has any, then each
/// other machine in the order its first folder came. Within a machine the order is kept.
export function byMachine<T extends { peer?: string }>(projects: T[]): T[] {
  const len = projects.length;
  if (len < 2) return projects;
  const firstPeer = projects[0]!.peer ?? "";
  let splitAt = -1;
  for (let i = 1; i < len; i += 1) {
    if ((projects[i]!.peer ?? "") !== firstPeer) {
      splitAt = i;
      break;
    }
  }
  if (splitAt < 0) return projects;
  let local: T[] | undefined;
  const remoteIds: string[] = [];
  const remoteBuckets: T[][] = [];
  let remoteIndex: Map<string, number> | undefined;
  if (firstPeer === "") {
    local = projects.slice(0, splitAt);
  } else {
    remoteIds.push(firstPeer);
    remoteBuckets.push(projects.slice(0, splitAt));
  }
  for (let i = splitAt; i < len; i += 1) {
    const project = projects[i]!;
    const id = project.peer ?? "";
    if (id === "") {
      if (local === undefined) local = [project];
      else local.push(project);
    } else if (remoteIndex !== undefined) {
      const idx = remoteIndex.get(id);
      if (idx !== undefined) remoteBuckets[idx]!.push(project);
      else {
        remoteIndex.set(id, remoteBuckets.length);
        remoteIds.push(id);
        remoteBuckets.push([project]);
      }
    } else {
      let found = -1;
      for (let j = 0; j < remoteIds.length; j += 1) {
        if (remoteIds[j] === id) {
          found = j;
          break;
        }
      }
      if (found >= 0) {
        remoteBuckets[found]!.push(project);
      } else {
        remoteIds.push(id);
        remoteBuckets.push([project]);
        if (remoteIds.length === 8) {
          remoteIndex = new Map<string, number>();
          for (let j = 0; j < remoteIds.length; j += 1) remoteIndex.set(remoteIds[j]!, j);
        }
      }
    }
  }
  const out: T[] = [];
  if (local !== undefined) {
    for (let i = 0; i < local.length; i += 1) out.push(local[i]!);
  }
  for (let b = 0; b < remoteBuckets.length; b += 1) {
    const rows = remoteBuckets[b]!;
    for (let i = 0; i < rows.length; i += 1) out.push(rows[i]!);
  }
  return out;
}

/// Row key → the machine whose heading goes over that row: the first folder of each machine, except
/// a list that is only this Mac's.
export function machineHeadings(shown: readonly Project[]): Map<string, { peer?: string; host?: string }> {
  const headings = new Map<string, { peer?: string; host?: string }>();
  const len = shown.length;
  if (len === 0) return headings;
  let sawPeer = false;
  let pendingLocal: Project | undefined;
  let previous: string | null = null;
  for (let i = 0; i < len; i += 1) {
    const project = shown[i]!;
    const peer = project.peer;
    const id = peer ?? "";
    if (!sawPeer) {
      if (peer) {
        sawPeer = true;
        if (pendingLocal !== undefined) {
          headings.set(rowKey(pendingLocal), { peer: pendingLocal.peer, host: pendingLocal.host });
          pendingLocal = undefined;
        }
        headings.set(rowKey(project), { peer, host: project.host });
      } else if (previous === null) {
        pendingLocal = project;
      }
    } else if (id !== previous) {
      headings.set(rowKey(project), { peer, host: project.host });
    }
    previous = id;
  }
  return headings;
}
