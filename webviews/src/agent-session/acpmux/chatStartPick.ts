// What a new chat split from a started chat starts as (Austin, 2026-12-02: "cmd D and cmd shift D should
// inherit the settings from the gui that is currently selected where cmd N does the last one that was
// used"; "the new chat screen like a normal composer menu but with the cloud stuff selected similar to the
// cloud chat when it launched").
//
// A started chat's page sends the app its agent, model, Cloud level and place (`chat.startPick`) whenever
// they change; Split Right and Split Down from it open a New Tab page whose context carries them back
// (AgentPaneNewTab `startAs`, AgentChatStartPick in Swift). That page draws them on its chips and Where
// menu, and nothing else: they are never written to the remembered picks (lastPick.ts, cloudLastPick.ts),
// so Cmd+N and Cmd+T keep starting on the last pick, and nothing is applied to a session without the
// person's own Send (#72469 reverted carrying effort, mode and Fast into a start with no click behind them).
import { useEffect } from "react";
import { chatMachine, chatPlace } from "./chatMachine";
import { isDefaultChoice } from "./defaultChoice";
import type { AcpmuxSnapshot } from "./model";
import { postNative } from "./native";

export type ChatStartPlace = "local" | "cloud" | "machine";

/// `effort` is carried for a Cloud chat only: a Cloud start sends its level with its pick. This Mac's level
/// is a session option, which the host applies only on a click.
export type ChatStartPick = {
  harness?: string;
  model?: string;
  effort?: string;
  place?: ChatStartPlace;
  peer?: string;
};

/// Canonical key for a `startAs` pick so NewTabScreen tracks which split pick it applied in place.
export function startAsKey(pick: ChatStartPick | undefined): string | undefined {
  if (!pick) return undefined;
  return `${pick.place ?? ""}\0${pick.peer ?? ""}\0${pick.harness ?? ""}\0${pick.model ?? ""}\0${pick.effort ?? ""}`;
}

/// Where a started chat runs, as a new chat's Where names it: Cloud for a chat on a Cloud machine, the peer
/// for a chat acpmux runs on another machine it lists, This Mac for one this Mac's acpmux runs. Undefined for
/// a chat reached over the app's wire to another machine that is no Cloud of the person's: this Mac's New Tab
/// names no such place.
export function chatStartPlace(
  snapshot: Pick<AcpmuxSnapshot, "summary" | "origin" | "ownerCloud" | "peerKinds">,
): { place: ChatStartPlace; peer?: string } | undefined {
  const summary = snapshot.summary;
  const route = chatPlace(snapshot);
  if (chatMachine(summary, undefined, snapshot.peerKinds, route).kind === "cloud") return { place: "cloud" };
  if (summary?.peer) return { place: "machine", peer: summary.peer };
  if (route.origin === "remote" || route.origin === "peer" || (summary?.host && summary.hostKind !== "local"))
    return undefined;
  return { place: "local" };
}

/// The pick a started chat sends: its agent, its model (none for the agent's own default), its level when it
/// runs on Cloud, and its place. Undefined while it names no agent.
export function chatStartPick(
  chat: { harness?: string; model?: string; effort?: string },
  snapshot: Pick<AcpmuxSnapshot, "summary" | "origin" | "ownerCloud" | "peerKinds">,
): ChatStartPick | undefined {
  if (!chat.harness) return undefined;
  const where = chatStartPlace(snapshot);
  const model = chat.model && !isDefaultChoice({ id: chat.model }) ? chat.model : undefined;
  const effort = where?.place === "cloud" && chat.effort && chat.effort !== "default" ? chat.effort : undefined;
  return {
    harness: chat.harness,
    ...(model ? { model } : {}),
    ...(effort ? { effort } : {}),
    ...(where ? { place: where.place } : {}),
    ...(where?.peer ? { peer: where.peer } : {}),
  };
}

/// Sends `pick` to the app each time it changes (`chat.startPick`). Undefined (a New Tab's chips, a harness
/// still switching) sends nothing, so it never clears what the chat's own composer sent. An app without the
/// op refuses it, which changes nothing.
export function useChatStartPick(
  pick: ChatStartPick | undefined,
  post: (method: string, params: Record<string, unknown>) => Promise<unknown> = postNative,
): void {
  const hasPick = pick !== undefined;
  const harness = pick?.harness;
  const model = pick?.model;
  const effort = pick?.effort;
  const place = pick?.place;
  const peer = pick?.peer;
  useEffect(() => {
    if (!hasPick) return;
    const payload: Record<string, unknown> = {};
    if (harness !== undefined) payload.harness = harness;
    if (model !== undefined) payload.model = model;
    if (effort !== undefined) payload.effort = effort;
    if (place !== undefined) payload.place = place;
    if (peer !== undefined) payload.peer = peer;
    void post("chat.startPick", payload).catch(() => undefined);
  }, [hasPick, harness, model, effort, place, peer, post]);
}

function text(value: unknown, max: number): string | undefined {
  return typeof value === "string" && value !== "" && value.length <= max ? value : undefined;
}

/// The New Tab context's `startAs` (a split from a chat): undefined for any other New Tab, and for a value
/// naming neither an agent nor a place.
export function readStartAs(value: unknown): ChatStartPick | undefined {
  if (typeof value !== "object" || value === null) return undefined;
  const object = value as Record<string, unknown>;
  const harness = text(object.harness, 128);
  const model = text(object.model, 256);
  const effort = text(object.effort, 128);
  const named = text(object.place, 16);
  const peer = named === "machine" ? text(object.peer, 256) : undefined;
  const place: ChatStartPlace | undefined =
    named === "local" || named === "cloud" || (named === "machine" && peer) ? named : undefined;
  if (!harness && !place) return undefined;
  return {
    ...(harness ? { harness } : {}),
    ...(harness && model ? { model } : {}),
    ...(harness && effort ? { effort } : {}),
    ...(place ? { place } : {}),
    ...(place === "machine" && peer ? { peer } : {}),
  };
}
