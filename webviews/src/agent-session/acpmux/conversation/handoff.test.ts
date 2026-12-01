// l10n-allow-file: test fixtures.
// A moved chat's "Handed off to …" divider (handoff.ts): its words from the `transferred_in`
// record's `device`, with the older record that names none.
import { expect, test } from "bun:test";
import { handoffDevice, handoffText } from "./handoff";

const t = (key: string, values: Record<string, string> = {}) =>
  key === "notice.handedOffToCloud"
    ? "Handed off to Cloud"
    : key === "notice.handedOffTo"
      ? `Handed off to ${values.device}`
      : "Handed off here";

test("a move to a Cloud machine reads Handed off to Cloud, whatever the machine is called", () => {
  const msg = { transferId: "t1", device: { name: "ip-10-0-3-7", place: "cloud", arch: "x86_64" } };
  expect(handoffDevice(msg)).toEqual({ cloud: true, name: "ip-10-0-3-7" });
  expect(handoffText(msg, t as never)).toBe("Handed off to Cloud");
});

test("a move to a device names it", () => {
  const msg = { device: { name: " Lena's MacBook Pro ", place: "device" } };
  expect(handoffText(msg, t as never)).toBe("Handed off to Lena's MacBook Pro");
});

test("an older record, or a device with no name, reads Handed off here", () => {
  expect(handoffText({ transferId: "t1", from: "peer-a", epoch: 3 }, t as never)).toBe("Handed off here");
  expect(handoffText({ device: { place: "device", name: "" } }, t as never)).toBe("Handed off here");
  expect(handoffText({ device: "laptop" }, t as never)).toBe("Handed off here");
  expect(handoffText(undefined, t as never)).toBe("Handed off here");
});
