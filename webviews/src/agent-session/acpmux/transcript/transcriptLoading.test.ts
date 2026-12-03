import { describe, expect, test } from "bun:test";
import { transcriptLoading } from "./transcriptLoading";

// ask-018206d8b6: a chat whose kept tail drew no row opened on an empty, see-through pane with no
// loading mark until acpmux's attach answered.
describe("transcriptLoading", () => {
  const chat = { sessionId: "s1" } as const;
  test("a chat not yet read is loading", () => {
    expect(transcriptLoading(chat, 0, undefined)).toBe(true);
    expect(transcriptLoading(chat, 3, undefined)).toBe(true);
  });
  test("a kept tail that drew no row stays loading until the attach answers", () => {
    expect(transcriptLoading({ ...chat, chatRead: true }, 0, undefined)).toBe(true);
    expect(transcriptLoading({ ...chat, chatRead: true, chatAttached: true }, 0, undefined)).toBe(false);
  });
  test("a kept tail with rows on screen is read", () => {
    expect(transcriptLoading({ ...chat, chatRead: true }, 4, undefined)).toBe(false);
  });
  test("an offline peer copy has no attach coming", () => {
    expect(transcriptLoading({ ...chat, chatRead: true, peerCopy: { peer: "m", offline: true } }, 0, undefined)).toBe(
      false,
    );
  });
  test("no chat, or a subagent's view with its records read, never loads", () => {
    expect(transcriptLoading({}, 0, undefined)).toBe(false);
    expect(transcriptLoading(chat, 0, { reading: false })).toBe(false);
  });
  test("a subagent's view loads while its records are read and none of its rows show", () => {
    expect(transcriptLoading(chat, 0, { reading: true })).toBe(true);
    expect(transcriptLoading({ ...chat, chatRead: true, chatAttached: true }, 0, { reading: true })).toBe(true);
    expect(transcriptLoading(chat, 2, { reading: true })).toBe(false);
  });
});
