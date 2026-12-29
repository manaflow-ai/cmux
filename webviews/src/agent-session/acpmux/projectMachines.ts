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
  let localCount = firstPeer === "" ? splitAt : 0;
  const remoteIds: string[] = [];
  const remoteCounts: number[] = [];
  if (firstPeer !== "") {
    remoteIds.push(firstPeer);
    remoteCounts.push(splitAt);
  }
  let overflow = false;
  for (let i = splitAt; i < len; i += 1) {
    const id = projects[i]!.peer ?? "";
    if (id === "") {
      localCount += 1;
      continue;
    }
    let found = -1;
    for (let j = 0; j < remoteIds.length; j += 1) {
      if (remoteIds[j] === id) {
        found = j;
        break;
      }
    }
    if (found >= 0) {
      remoteCounts[found]! += 1;
    } else if (remoteIds.length < 8) {
      remoteIds.push(id);
      remoteCounts.push(1);
    } else {
      overflow = true;
      break;
    }
  }
  if (!overflow) {
    const out = new Array<T>(len);
    let localWrite = 0;
    let offset = localCount;
    for (let j = 0; j < remoteCounts.length; j += 1) {
      const count = remoteCounts[j]!;
      remoteCounts[j] = offset;
      offset += count;
    }
    const rLen = remoteIds.length;
    for (let i = 0; i < len; i += 1) {
      const project = projects[i]!;
      const id = project.peer ?? "";
      if (id === "") {
        out[localWrite++] = project;
      } else {
        for (let j = 0; j < rLen; j += 1) {
          if (remoteIds[j] === id) {
            out[remoteCounts[j]!++] = project;
            break;
          }
        }
      }
    }
    return out;
  }
  const machines = new Map<string, T[]>();
  for (let i = 0; i < len; i += 1) {
    const project = projects[i]!;
    const id = project.peer ?? "";
    const rows = machines.get(id);
    if (rows !== undefined) rows.push(project);
    else machines.set(id, [project]);
  }
  const out = new Array<T>(len);
  let write = 0;
  const local = machines.get("");
  if (local !== undefined) {
    for (let i = 0; i < local.length; i += 1) out[write++] = local[i]!;
    machines.delete("");
  }
  for (const rows of machines.values()) {
    for (let i = 0; i < rows.length; i += 1) out[write++] = rows[i]!;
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
    const id = project.peer ?? "";
    if (!sawPeer) {
      if (project.peer) {
        sawPeer = true;
        if (pendingLocal !== undefined) {
          headings.set(rowKey(pendingLocal), { peer: pendingLocal.peer, host: pendingLocal.host });
          pendingLocal = undefined;
        }
        headings.set(rowKey(project), { peer: project.peer, host: project.host });
      } else if (previous === null) {
        pendingLocal = project;
      }
    } else if (id !== previous) {
      headings.set(rowKey(project), { peer: project.peer, host: project.host });
    }
    previous = id;
  }
  return headings;
}
