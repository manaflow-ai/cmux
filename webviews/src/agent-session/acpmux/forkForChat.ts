/// RFD 0168 piece 2b: the App's fork of this page's Cloud machine for a new chat
/// (`cloud.forkForChat`, AgentPaneForkForChat.swift), with the person's own token. Answers the copy's
/// machine id; a refusal rejects, and the caller falls back (forkFallback.ts).

import { postNative } from "./native";

export async function forkForChat(machine: string, clientKey: string): Promise<string | undefined> {
  const reply = await postNative<{ fork?: unknown }>("cloud.forkForChat", { machine, clientKey });
  return typeof reply?.fork === "string" && reply.fork ? reply.fork : undefined;
}
