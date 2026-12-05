import { describe, expect, test } from "bun:test";

import { looksLikeSecret } from "../services/cliFeedback/secretCheck";

describe("cli feedback secret check", () => {
  test("finds common key and token shapes", () => {
    for (const text of [
      "-----BEGIN OPENSSH PRIVATE KEY-----\nabc",
      "-----BEGIN PRIVATE KEY-----",
      "token ghp_abcdefghijklmnopqrstuvwxyz0123456789",
      "github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123456789ABCD",
      "key sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345",
      "OPENAI sk-proj-abc123defghijklmnopqrstuvwxyz",
      "AKIAABCDEFGHIJKLMNOP",
      "xoxb-123456789012-abcdefghij",
      "cmux_pat_abcdefghijklmnop1234",
      "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
    ]) {
      expect(looksLikeSecret("title", text)).toBe(true);
    }
  });

  test("checks every field it is given", () => {
    expect(looksLikeSecret("Split pane loses focus", "", "0.9.1", "ghp_abcdefghijklmnopqrstuvwxyz0123456789")).toBe(true);
  });

  test("a long run of JWT-like text is scanned quickly", () => {
    const started = performance.now();
    expect(looksLikeSecret("title", "eyJ-".repeat(5_000))).toBe(false);
    expect(performance.now() - started).toBeLessThan(250);
  });

  test("leaves ordinary reports alone", () => {
    for (const text of [
      "cmux split --right loses focus after sk- prefix is typed",
      "The task-runner crashed in ghp_ handling",
      "Ran AKIA in a sentence",
      "See https://cmux.com/docs/next/cli for details",
      "eyJ is how a JWT starts",
      "sk-learn-pipeline-transformer-issue in the docs",
    ]) {
      expect(looksLikeSecret("Split pane loses focus", text)).toBe(false);
    }
  });
});
