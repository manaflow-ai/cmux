// The Chief chat's people for the shared chat faces (Faces.tsx), read from Home's own model
// (pages/home-channels/types.ts): the same header faces as a regular
// agent chat, one component, one adapter per source (participants.ts reads acpmux's records; this
// reads Home's). Leo, 2026-10-26: "also chief chats we need multiplayer".
//
// Home draws each message's author itself (its avatar and name). It has members, typing
// (`conversation-typing {conversation, participant, on}`, store.ts `snapshot.typing`) and who has
// the chat open (the owner's `conversation-presence`, store.ts `snapshot.viewing`). Whoever types
// counts as here too.
import type { HomeParticipant } from "../../../pages/home-channels/types";
import { participant, type ChatPresence, type Participant } from "./participants";

/// A Home participant as a face: people only; a Chief or an agent keeps Home's own mark.
export function chiefParticipant(person: HomeParticipant | undefined): Participant | undefined {
  if (!person || person.kind !== "human") return undefined;
  return participant(person.id, person.name);
}

/// The chat's presence from Home: `members` the conversation's own participants, `typing` the
/// participant ids typing now (store.ts), `viewing` the ids its owner says have it open, when it
/// says. Only members draw; the reader and agents are left out.
export function chiefPresence(
  members: ReadonlyMap<string, HomeParticipant>,
  me: string,
  typing: readonly string[],
  viewing: readonly string[] = [],
): ChatPresence {
  const typingLen = typing.length;
  const viewingLen = viewing.length;
  if (typingLen === 0 && viewingLen === 0) return { viewing: [], typing: [] };

  const typers: Participant[] = [];
  let typerRawIds: string[] | undefined;
  let typerById: Map<string, Participant> | undefined;
  let singleTyperId: string | undefined;
  let singleTyper: Participant | undefined;

  if (typingLen === 1) {
    const id = typing[0]!;
    if (id !== me) {
      const person = chiefParticipant(members.get(id));
      if (person) {
        typers.push(person);
        singleTyperId = id;
        singleTyper = person;
      }
    }
  } else if (typingLen > 1) {
    const seenTyping = new Set<string>();
    for (let i = 0; i < typingLen; i += 1) {
      const id = typing[i]!;
      if (id === me || seenTyping.has(id)) continue;
      seenTyping.add(id);
      const person = chiefParticipant(members.get(id));
      if (person) {
        typers.push(person);
        if (viewingLen > 0) {
          if (!typerById) {
            typerById = new Map();
            typerRawIds = [];
          }
          typerById.set(id, person);
          typerRawIds!.push(id);
        }
      }
    }
  }

  if (viewingLen === 0) {
    return { viewing: typers.length === 0 ? [] : typers.slice(), typing: typers };
  }

  const here: Participant[] = [];
  if (viewingLen === 1 && typers.length === 0) {
    const id = viewing[0]!;
    if (id !== me) {
      const person = chiefParticipant(members.get(id));
      if (person) here.push(person);
    }
    return { viewing: here, typing: typers };
  }

  const seenHere = new Set<string>();
  for (let i = 0; i < viewingLen; i += 1) {
    const id = viewing[i]!;
    if (id === me || seenHere.has(id)) continue;
    seenHere.add(id);
    const reused = typerById ? typerById.get(id) : id === singleTyperId ? singleTyper : undefined;
    const person = reused ?? chiefParticipant(members.get(id));
    if (person) here.push(person);
  }
  if (singleTyper !== undefined && singleTyperId !== undefined) {
    if (!seenHere.has(singleTyperId)) {
      here.push(singleTyper);
    }
  } else if (typerRawIds) {
    for (let i = 0; i < typerRawIds.length; i += 1) {
      const rawId = typerRawIds[i]!;
      if (!seenHere.has(rawId)) {
        seenHere.add(rawId);
        here.push(typers[i]!);
      }
    }
  }
  return { viewing: here, typing: typers };
}
