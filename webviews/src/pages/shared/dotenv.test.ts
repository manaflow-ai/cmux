// https://github.com/manaflow-ai/cmux/issues/66913: the .env text a paste into a Cloud Environment
// variable's name splits into rows.
import { describe, expect, test } from "bun:test";
import { KEY_SHAPED, mergeDotenv, parseDotenv, pasteVariables } from "./dotenv";

test("parseDotenv reads KEY=value lines, export, quotes and comments", () => {
  expect(
    parseDotenv(
      [
        "# comment",
        "export A=1",
        "B = two words # trailing",
        'C="quoted # kept\\nline"',
        "D='single $raw'",
        "E=",
        "F=a=b",
        "not a pair",
        "1BAD=x",
        "A=last",
      ].join("\r\n"),
    ),
  ).toEqual([
    { name: "B", value: "two words" },
    { name: "C", value: "quoted # kept\nline" },
    { name: "D", value: "single $raw" },
    { name: "E", value: "" },
    { name: "F", value: "a=b" },
    { name: "A", value: "last" },
  ]);
});

test("a plain name is not a .env", () => {
  expect(parseDotenv("OPENAI_API_KEY")).toBeNull();
  expect(parseDotenv("# only a comment\n")).toBeNull();
});

test("parseDotenv splits TextEdit / rich-text line separators, bare CR, BOM, and smart quotes", () => {
  expect(
    parseDotenv(
      "\ufeffAUSTIN=1\nLAWRENCE=cringe\u2028LEO=troll\u2028LUCAS=joker\rEXTRA=\u201csmart\u201d\u2029SINGLE=\u2018ok\u2019",
    ),
  ).toEqual([
    { name: "AUSTIN", value: "1" },
    { name: "LAWRENCE", value: "cringe" },
    { name: "LEO", value: "troll" },
    { name: "LUCAS", value: "joker" },
    { name: "EXTRA", value: "smart" },
    { name: "SINGLE", value: "ok" },
  ]);
});

test("pasteVariables fills the pasted row, adds rows under it and updates keys already listed", () => {
  const rows = [
    { name: "KEEP", value: "1" },
    { name: "", value: "" },
    { name: "TOKEN", secret: "vault" },
  ];
  expect(
    pasteVariables(rows, 1, [
      { name: "A", value: "a" },
      { name: "TOKEN", value: "t" },
      { name: "B", value: "b" },
    ]),
  ).toEqual([
    { name: "KEEP", value: "1" },
    { name: "A", value: "a" },
    { name: "B", value: "b" },
    { name: "TOKEN", value: "t" },
  ]);
});

describe("mergeDotenv", () => {
  const make = (pair: { name: string; value: string }) => ({ id: `new-${pair.name}`, ...pair });
  test("a paste into the blank row fills it and adds a row per pair", () => {
    const rows = [{ id: "a", name: "", value: "" }];
    const next = mergeDotenv(rows, 0, parseDotenv("A=1\nB=2")!, make);
    expect(next).toEqual([
      { id: "new-A", name: "A", value: "1" },
      { id: "new-B", name: "B", value: "2" },
    ]);
  });
  test("a key another row has takes the new value there and keeps that row's other fields", () => {
    type Row = { id: string; name: string; value: string; hosts?: string };
    const rows: Row[] = [
      { id: "s", name: "TOKEN", value: "", hosts: "api.example.com" },
      { id: "b", name: "", value: "" },
    ];
    const next = mergeDotenv(rows, 1, parseDotenv("TOKEN=x\nPORT=3000")!, (pair): Row => ({ id: "n", ...pair }));
    expect(next).toEqual([
      { id: "s", name: "TOKEN", value: "x", hosts: "api.example.com" },
      { id: "n", name: "PORT", value: "3000" },
    ]);
  });
  test("a paste into a filled row's value keeps the row and adds the pairs under it", () => {
    const rows = [
      { id: "a", name: "A", value: "1" },
      { id: "c", name: "C", value: "3" },
    ];
    expect(mergeDotenv(rows, 0, parseDotenv("B=2\nD=4")!, make).map((row) => row.name)).toEqual(["A", "B", "D", "C"]);
  });
  test("a replaceAt paste overrides an unrelated row and keeps order when updating contiguous matched keys", () => {
    const unrelated = [
      { id: "a", name: "OLD", value: "0" },
      { id: "b", name: "KEEP", value: "9" },
    ];
    expect(
      mergeDotenv(unrelated, 0, parseDotenv("AUSTIN=1\nLAWRENCE=cringe")!, make, true).map((r) => [r.name, r.value]),
    ).toEqual([
      ["AUSTIN", "1"],
      ["LAWRENCE", "cringe"],
      ["KEEP", "9"],
    ]);
    const matching = [
      { id: "a", name: "AUSTIN", value: "old" },
      { id: "b", name: "LAWRENCE", value: "old" },
    ];
    expect(
      mergeDotenv(matching, 0, parseDotenv("AUSTIN=1\nLAWRENCE=cringe\nLEO=troll\nLUCAS=joker")!, make, true).map(
        (r) => [r.name, r.value],
      ),
    ).toEqual([
      ["AUSTIN", "1"],
      ["LAWRENCE", "cringe"],
      ["LEO", "troll"],
      ["LUCAS", "joker"],
    ]);
  });
});

test("KEY_SHAPED marks credentials and leaves plain names alone", () => {
  for (const name of ["OPENAI_API_KEY", "GITHUB_TOKEN", "DB_PASSWORD", "STRIPE_SECRET_KEY"])
    expect(KEY_SHAPED.test(name)).toBe(true);
  for (const name of ["NODE_ENV", "PORT", "TOKENIZER_MODEL", "DATABASE_URL"]) expect(KEY_SHAPED.test(name)).toBe(false);
});
