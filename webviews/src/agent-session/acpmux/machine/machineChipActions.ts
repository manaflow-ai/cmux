// The machine chip's calls bound to a chat (MachineChip.tsx, MachineRowMenu.tsx, the native Session Info row): a
// sibling of the component so the component file exports only components (Fast Refresh).
import type { OffloadKind } from "../environments";
import type { HeaderMoveTargetKind } from "../header/headerState";
import { placeActions, type PlaceClaims } from "../place/usePlace";
import type { MachineChipActions } from "./MachineChip";

/// The calls the chip's rows make, bound to the chat. The moves are the composer's own (`onOffload`,
/// `onMoveTo`); a refused Cancel or Retry says its plain error in `say`.
export function machineChipActions(
  session: string,
  move: (kind: OffloadKind) => void,
  moveTo: (id: string, targetKind?: HeaderMoveTargetKind) => void,
  say?: (text: string) => void,
  claims?: () => PlaceClaims,
): MachineChipActions {
  const place = placeActions(session, say, claims);
  return { move, moveTo, cancel: place.cancel, retry: place.retry };
}
