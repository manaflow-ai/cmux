import { expect, test } from "bun:test";
import { holdsSendOnRefusal, peerStartRefused, standingPeerRefusal } from "./peerStartRefusal";

const refusedFolder =
  "a remote Claude session needs a git checkout or a scratch folder as its working folder: /work/all isn't a checkout.";

test("a start a machine refused is said in the machine's words", () => {
  expect(peerStartRefused("build-box", 3, `  ${refusedFolder}  `, "The request was refused.")).toEqual({
    peer: "build-box",
    pick: 3,
    text: refusedFolder,
  });
});

test("a refusal with no words still says something", () => {
  expect(peerStartRefused("build-box", 1, undefined, "The request was refused.").text).toBe("The request was refused.");
  expect(peerStartRefused("build-box", 1, "   ", "The request was refused.").text).toBe("The request was refused.");
});

test("a long refusal is cut, not dumped", () => {
  const text = peerStartRefused("build-box", 1, "x".repeat(5000), "refused").text;
  expect(text.length).toBe(600);
  expect(text.endsWith("…")).toBe(true);
});

// The bug: the machine refused the folder, the page kept the chat on this Mac, and Send ran here.
test("Send waits while the machine picked last refused the start", () => {
  const refusal = peerStartRefused("build-box", 4, refusedFolder, "refused");
  expect(holdsSendOnRefusal(refusal, 4)).toBe(true);
  expect(standingPeerRefusal(refusal, 4)).toBe(refusal);
});

test("picking a place again lifts the hold", () => {
  const refusal = peerStartRefused("build-box", 4, refusedFolder, "refused");
  expect(holdsSendOnRefusal(refusal, 5)).toBe(false);
  expect(standingPeerRefusal(refusal, 5)).toBeUndefined();
});

test("no refusal holds nothing", () => {
  expect(holdsSendOnRefusal(undefined, 0)).toBe(false);
});
