import { describe, expect, test } from "bun:test";
import { hashFile } from "../src/pages/home-channels/attachmentService";
import { participantNames } from "../src/pages/home-channels/RunCard";
import { readersOf } from "../src/pages/home-channels/transcript/rows";
import type { HomeParticipant } from "../src/pages/home-channels/types";

describe("Wave 98 — home-channels hot paths", () => {
  test("readersOf filters out self and sorts deterministically by participant id", () => {
    expect(readersOf(undefined, "me")).toEqual([]);
    expect(
      readersOf(
        {
          zoe: { seq: 5, at: 500 },
          me: { seq: 9, at: 900 },
          ada: { seq: 3, at: 300 },
        },
        "me",
      ),
    ).toEqual([
      { id: "ada", seq: 3, at: 300 },
      { id: "zoe", seq: 5, at: 500 },
    ]);
  });

  test("participantNames builds id -> name map directly and reuses empty map", () => {
    expect(participantNames(undefined).size).toBe(0);
    expect(participantNames(new Map())).toBe(participantNames(undefined));
    const people = new Map<string, HomeParticipant>([
      ["a", { id: "a", name: "Ada", kind: "human", chief: false }],
      ["b", { id: "b", name: "Chief", kind: "agent", chief: true }],
    ]);
    const names = participantNames(people);
    expect(names.get("a")).toBe("Ada");
    expect(names.get("b")).toBe("Chief");
    expect(names.size).toBe(2);
  });

  test("hashFile computes exact SHA-256 hex digest without intermediate spread arrays", async () => {
    const empty = new Blob([]);
    expect(await hashFile(empty)).toBe("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    const abc = new Blob(["abc"]);
    expect(await hashFile(abc)).toBe("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  });
});
