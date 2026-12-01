// The divider a moved chat's transcript draws where the move happened (Leo, 2026-12-01, on another
// product's Move to Cloud: "thsi is the handoff state we need"): one quiet line, "Handed off to
// Cloud" or "Handed off to <device>", from the durable `transferred_in` record the chat's log keeps
// on the machine it landed on (acpmux `hub/transfer_in.rs`, its `device` from `device_facts.rs`).
// A chat moved there and back keeps both lines, each where its move happened. A record from an
// older cmux names no device: "Handed off here".

import { translate } from "../i18n";

/// The `device` a `transferred_in` record names: Cloud or not, and its name.
export type HandoffDevice = { cloud: boolean; name: string };

/// The device of a `transferred_in` record's `msg`, if it names one (`place` is `cloud` on a cmux
/// Cloud machine, `device` elsewhere).
export function handoffDevice(msg: unknown): HandoffDevice | undefined {
  const device = (msg as { device?: unknown } | undefined)?.device;
  if (!device || typeof device !== "object") return undefined;
  const { place, name } = device as { place?: unknown; name?: unknown };
  if (typeof place !== "string" || !place) return undefined;
  return { cloud: place === "cloud", name: typeof name === "string" ? name.trim() : "" };
}

/// The divider's words for a `transferred_in` record.
export function handoffText(msg: unknown, t: typeof translate = translate): string {
  const device = handoffDevice(msg);
  if (device?.cloud) return t("notice.handedOffToCloud");
  if (device?.name) return t("notice.handedOffTo", { device: device.name });
  return t("notice.handedOff");
}
