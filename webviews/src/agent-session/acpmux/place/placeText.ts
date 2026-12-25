import type { Translate } from "../i18n";
import type { PlaceState } from "./placeModel";

/// The place's name: the chat's own VM when known.
export function cloudLabel(place: PlaceState, t: Translate): string {
  return place.cloudName ?? t("place.cloud");
}

export function placeName(place: PlaceState, t: Translate): string {
  return place.at === "cloud" ? cloudLabel(place, t) : t("place.thisMac");
}
