import type { IncomingMessage } from "./incomingMessage";

/// The one sender of a group's messages, the one that best names its session and harness, or
/// nothing when two or more sessions sent (the head then draws the messages glyph). A sender is its
/// session when one is known, else what its chat is asked for by (`lookup`), else its name, as
/// pendingMessages.ts `bySender` groups them; two sessions that share a name are two senders, and
/// so are two harnesses (cmux#30821).
export function groupSender(messages: readonly (IncomingMessage | undefined)[]): IncomingMessage | undefined {
  let senderKind: 0 | 1 | 2 | 3 = 0;
  let senderVal: string | undefined;
  let singleHarness: string | undefined;
  let lastWithHarness: IncomingMessage | undefined;
  let lastWithSession: IncomingMessage | undefined;
  let lastKnown: IncomingMessage | undefined;
  for (let i = 0; i < messages.length; i += 1) {
    const message = messages[i];
    if (!message) continue;
    const kind: 1 | 2 | 3 = message.sessionId ? 1 : message.lookup ? 2 : 3;
    const val = kind === 1 ? message.sessionId : kind === 2 ? message.lookup : message.name;
    if (senderKind === 0) {
      senderKind = kind;
      senderVal = val;
    } else if (senderKind !== kind || senderVal !== val) {
      return undefined;
    }
    if (message.harness) {
      if (singleHarness === undefined) singleHarness = message.harness;
      else if (singleHarness !== message.harness) return undefined;
      lastWithHarness = message;
    }
    if (message.sessionId) lastWithSession = message;
    lastKnown = message;
  }
  if (senderKind === 0) return undefined;
  return lastWithHarness ?? lastWithSession ?? lastKnown;
}
