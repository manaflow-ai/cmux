import { readFrames, type TurnFrame } from "./turnFrames";

/// An opted-in read may report pending when its capture wait expires. Older daemons omit this flag
/// and return once. Like turnShots, reject after bounded retries so the cache keeps only definites.
export async function readSettledTurnFrames(read: () => Promise<unknown>): Promise<TurnFrame[]> {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const reply = await read();
    if (!reply || typeof reply !== "object" || (reply as { pending?: unknown }).pending !== true)
      return readFrames(reply);
  }
  // l10n-allow: TurnFramesCache retry.
  throw new Error("turn frames still being taken");
}
