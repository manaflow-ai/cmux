// AutoCloud's threshold (AutoCloudThreshold.tsx) as the scheduler's reserve setting, `cloud.autoReservePercent`
// (cmux-host-budget reserve.rs, RFD 0072): the share kept for the person, seen from the other side.
import { RESERVE_STOPS, snapReserve } from "../place/autoReserveModel";

/// `track`: a slider with the agents' use now as a bar under it. `meter`: the reading's bar with the threshold a mark
/// on it, dragged. `stops`: the four stops as a segmented control, the reading as words.
export type AutoCloudThresholdLook = "track" | "meter" | "stops";

/// The thresholds the four reserve stops make, highest first: keep 0% is 100%, keep 75% is 25%.
export const THRESHOLD_STOPS = RESERVE_STOPS.map((keep) => 1 - keep);

/// The threshold a kept share makes, on a stop.
export function thresholdOfKeep(keep: number): number {
  return 1 - snapReserve(keep);
}

/// The kept share a threshold asks for (`cloud.autoReservePercent` / 100), on a stop.
export function keepOfThreshold(threshold: number): number {
  return snapReserve(1 - threshold);
}
