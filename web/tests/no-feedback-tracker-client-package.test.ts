// The feedback tracker is called with plain fetch (app/api/feedback/feedbackTracker.ts).
// Its vendor's client package must never come back as a dependency: this fails when
// any package.json, lockfile or Cargo manifest in the repository names it.
// The banned names are SHA-256 hashes so this public repository does not name the
// vendor; HQ's private notes list them.

import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const BANNED_NAME_HASHES = new Set([
  "367d81fa7c403d0fb214dafa348154f77c79088fe2088e6e08ce58954ac45d49",
]);

const MANIFEST =
  /(^|\/)(package\.json|package-lock\.json|bun\.lock|pnpm-lock\.yaml|yarn\.lock|Cargo\.toml|Cargo\.lock)$/;

const sha256 = (text: string) => createHash("sha256").update(text).digest("hex");

/** Package names and scopes `text` mentions, lowercased: `@scope/x` gives `scope`; `"name"` gives `name`. */
function namesIn(text: string): Set<string> {
  const names = new Set<string>();
  const lower = text.toLowerCase();
  for (const match of lower.matchAll(/@([a-z0-9][a-z0-9._~-]*)\//g)) names.add(match[1]);
  for (const match of lower.matchAll(/["'\s=]([a-z0-9][a-z0-9._~-]*)["'\s@=:]/g)) {
    names.add(match[1]);
  }
  return names;
}

function bannedIn(text: string, banned: Set<string>): string[] {
  return [...namesIn(text)].filter((name) => banned.has(sha256(name)));
}

const root = fileURLToPath(new URL("../..", import.meta.url));

describe("no feedback tracker client package", () => {
  test("the scanner finds a banned scope or name", () => {
    const banned = new Set([sha256("banned-vendor")]);
    expect(bannedIn('{"dependencies":{"@banned-vendor/feedback":"^1.0.0"}}', banned)).toEqual([
      "banned-vendor",
    ]);
    expect(bannedIn('"banned-vendor@1.2.3":\n  version "1.2.3"', banned)).toEqual(["banned-vendor"]);
    expect(bannedIn('{"dependencies":{"zod":"^4"}}', banned)).toEqual([]);
  });

  test("no manifest or lockfile in the repository names it", () => {
    const specs = ["package.json", "package-lock.json", "bun.lock", "pnpm-lock.yaml", "yarn.lock"]
      .concat(["Cargo.toml", "Cargo.lock"])
      .map((name) => `*${name}`);
    const listed = execFileSync("git", ["ls-files", "-z", "--", ...specs], {
      cwd: root,
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    });
    const files = listed.split("\0").filter((file: string) => MANIFEST.test(file));
    expect(files.length).toBeGreaterThan(0);
    const hits = files.flatMap((file: string) =>
      bannedIn(readFileSync(path.join(root, file), "utf8"), BANNED_NAME_HASHES).map(
        (name) => `${file}: ${name}`,
      ),
    );
    expect(hits).toEqual([]);
  });
});
