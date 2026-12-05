import type { Translate } from "../i18n";
import { isRawMachineId } from "../machineCardText";
import type { PlaceState } from "./placeModel";

/// The Cloud machine's name as a person reads it: none for a raw id or a pool lease's name (`isRawMachineId`).
export function cloudName(place: Pick<PlaceState, "cloudName">): string | undefined {
  const name = place.cloudName?.trim();
  return name && !isRawMachineId(name) ? name : undefined;
}

/// The place's name: the chat's own VM when it has a name of its own, else "Cloud".
export function cloudLabel(place: PlaceState, t: Translate): string {
  return cloudName(place) ?? t("place.cloud");
}

export function placeName(place: PlaceState, t: Translate): string {
  return place.at === "cloud" ? cloudLabel(place, t) : t("place.thisMac");
}

/// The control's face: the choice, and for Auto where it runs now.
export function faceText(place: PlaceState, t: Translate): string {
  if (place.move?.state === "moving") return t("place.faceMoving", { to: place.move.to });
  if (place.mode === "auto") return t(place.at === "cloud" ? "place.faceAutoCloud" : "place.faceAutoLocal");
  return t(place.mode === "cloud" ? "place.faceCloud" : "place.faceLocal");
}
