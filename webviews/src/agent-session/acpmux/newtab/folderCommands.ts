// The New Tab's `/` menu lists its agent's commands for the page's folder from a deferred chat, which
// answers only once the agent has started (Claude Code with many plugins: 5 to 12 s). Until then the
// menu lists what the person's newest chat of that agent in that folder listed: acpmux keeps each
// chat's last list, and every page can read it (`sessionCommands`), unlike the page's own memory,
// which a New Tab (a new page) starts without.
import type { SlashCommand } from "../slashCommands";
import type { AcpmuxSessionEntry } from "../sessionList";

/// How many of the newest chats are tried for a list, the newest first.
const MAX_CHATS = 3;

/// The person's newest chats on this Mac of `harness` in `folder` (at most three, the newest first),
/// whose command list stands in for the deferred chat's until that one answers. One pass over the
/// list, no sort of it.
export function folderChats(
  sessions: readonly Pick<AcpmuxSessionEntry, "sessionId" | "harness" | "cwd" | "updatedAt" | "peer">[],
  harness: string | undefined,
  folder: string | undefined,
): string[] {
  if (!harness || !folder) return [];
  let count = 0;
  let id0 = "";
  let id1 = "";
  let id2 = "";
  let ts0 = 0;
  let ts1 = 0;
  let ts2 = 0;
  for (let i = 0; i < sessions.length; i += 1) {
    const session = sessions[i]!;
    if (session.peer || session.harness !== harness || session.cwd !== folder) continue;
    const updatedAt = session.updatedAt ?? 0;
    if (count === 0) {
      id0 = session.sessionId;
      ts0 = updatedAt;
      count = 1;
    } else if (updatedAt > ts0) {
      id2 = id1;
      ts2 = ts1;
      id1 = id0;
      ts1 = ts0;
      id0 = session.sessionId;
      ts0 = updatedAt;
      if (count < MAX_CHATS) count += 1;
    } else if (count === 1) {
      id1 = session.sessionId;
      ts1 = updatedAt;
      count = 2;
    } else if (updatedAt > ts1) {
      id2 = id1;
      ts2 = ts1;
      id1 = session.sessionId;
      ts1 = updatedAt;
      if (count < MAX_CHATS) count += 1;
    } else if (count === 2) {
      id2 = session.sessionId;
      ts2 = updatedAt;
      count = 3;
    } else if (updatedAt > ts2) {
      id2 = session.sessionId;
      ts2 = updatedAt;
    }
  }
  if (count === 0) return [];
  if (count === 1) return [id0];
  if (count === 2) return [id0, id1];
  return [id0, id1, id2];
}

/// The agent's own commands: its skills, prompts and built-ins, not cmux's, an extension's or a saved prompt.
const agentsOwn = (command: SlashCommand) =>
  command.source === "agent" || command.source === "skill" || command.source === "prompt";

/// `listed` with `kept` (another chat's list) after it, while `listed` has none of the agent's own
/// (the deferred chat has not answered yet); else `listed`.
export function withFolderCommands(
  listed: readonly SlashCommand[],
  kept: readonly SlashCommand[] | undefined,
): readonly SlashCommand[] {
  if (!kept || kept.length === 0) return listed;
  const listedLen = listed.length;
  for (let i = 0; i < listedLen; i += 1) {
    if (agentsOwn(listed[i]!)) return listed;
  }
  const out: SlashCommand[] = [];
  for (let i = 0; i < listedLen; i += 1) out.push(listed[i]!);
  const keptLen = kept.length;
  for (let i = 0; i < keptLen; i += 1) {
    const cmd = kept[i]!;
    if (agentsOwn(cmd)) out.push(cmd);
  }
  return out;
}
