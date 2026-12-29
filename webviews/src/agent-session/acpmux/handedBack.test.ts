import { afterEach, expect, test } from "vitest";
import {
  giveBackUnlessRecorded,
  noteHandedBack,
  onHandedBackRecorded,
  promptRecorded,
  withoutHandedBack,
} from "./handedBack";

const heard: string[] = [];
let stop = onHandedBackRecorded((back) => heard.push(back.text));
afterEach(() => {
  heard.length = 0;
});

test("a timed-out prompt that acpmux records late leaves the composer once", () => {
  noteHandedBack("p1", { text: "fix the toolbar", attachments: [] });
  promptRecorded("p1");
  promptRecorded("p1");
  expect(heard).toEqual(["fix the toolbar"]);
});

test("a prompt nobody handed back is not announced", () => {
  promptRecorded("never-handed-back");
  expect(heard).toEqual([]);
  stop();
  stop = onHandedBackRecorded(() => undefined);
});

test("only the replayed words leave the draft; the next message stays", () => {
  expect(withoutHandedBack("old one\n\nnew one", "old one")).toBe("new one");
  expect(withoutHandedBack("a\n\nold one\n\nb", "old one")).toBe("a\n\nb");
  expect(withoutHandedBack("old one", "old one")).toBe("");
});

test("an edited copy is the person's own and stays", () => {
  expect(withoutHandedBack("old one, more", "old two")).toBe("old one, more");
  // Lumi on #56268: words appended to the restored copy keep the whole draft, not ", more".
  expect(withoutHandedBack("old one, more", "old one")).toBe("old one, more");
  expect(withoutHandedBack("so old one", "old one")).toBe("so old one");
  expect(withoutHandedBack("so old one\n\nold one", "old one")).toBe("so old one");
});

test("an untouched copy clears on a late ack; an edited one survives it", () => {
  const drafts: string[] = [];
  const off = onHandedBackRecorded((back) => drafts.push(withoutHandedBack("old one", back.text)));
  const offEdited = onHandedBackRecorded((back) => drafts.push(withoutHandedBack("old one, more", back.text)));
  noteHandedBack("late", { text: "old one", attachments: [] });
  promptRecorded("late");
  off();
  offEdited();
  expect(drafts).toEqual(["", "old one, more"]);
});

// Leo, 2026-11-29: "ok. when i sent off a prompt, the composer text stayed?" A lost prompt given
// back after its wait gave up was resent by the host's journal and queued, with Send now, while the
// composer still held its words.
test("a lost prompt given back leaves the composer when the host's resend is recorded", () => {
  const composer: string[] = [];
  const off = onHandedBackRecorded((back) => composer.splice(composer.indexOf(back.text), 1));
  const text = "> quoted\n\nwhy doesnt cmux own this?";
  expect(giveBackUnlessRecorded("lost-resent", { text, attachments: [] }, () => composer.push(text))).toBe(true);
  expect(composer).toEqual([text]);
  promptRecorded("lost-resent");
  expect(composer).toEqual([]);
  off();
});

test("a lost prompt acpmux already recorded never goes back to the composer", () => {
  promptRecorded("lost-already");
  let restored = false;
  expect(giveBackUnlessRecorded("lost-already", { text: "hi", attachments: [] }, () => (restored = true))).toBe(false);
  expect(restored).toBe(false);
});
