// Whether the snapshot's rows are a cached copy drawn before the live attach answered.
import type { AcpmuxSnapshot } from "../model";

export function drawsCopy(
  snapshot: Pick<AcpmuxSnapshot, "chatAttached" | "drewKeptTail" | "connection" | "peerCopy">,
): boolean {
  if (snapshot.chatAttached === true) return false;
  return (
    snapshot.drewKeptTail === true || snapshot.peerCopy !== undefined || snapshot.connection.startsWith("connecting")
  );
}
