// https://github.com/manaflow-ai/cmux/issues/66913: the .env text a paste into a Cloud Environment
// variable's name splits into rows.
import { expect, test } from "bun:test";
import { parseDotenv, pasteVariables } from "./dotenv";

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
