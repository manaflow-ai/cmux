// The real-acpmux harness's state directory and config.json are owner-only whatever the umask: acpmux
// refuses either when another account may write it, and the cmux-linux runners run under a umask of 002
// (run 46553659118, job 142323756311: "config.json is writable by another user (mode 664)").
import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { writeAcpmuxHome } from "./support/realAcpmux";

const made: string[] = [];
const before = process.umask();
afterEach(() => {
  process.umask(before);
  for (const dir of made.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function scratch(): string {
  const dir = mkdtempSync(path.join(os.tmpdir(), "real-acpmux-home-"));
  made.push(dir);
  return dir;
}

const othersMayWrite = (file: string) => (statSync(file).mode & 0o022) !== 0;

test("under a umask of 002 nothing in the state directory is writable by another account", () => {
  process.umask(0o002);
  const home = path.join(scratch(), "acpmux");
  writeAcpmuxHome(home, { defaultHarness: "codex" });
  expect(statSync(home).mode & 0o777).toBe(0o700);
  const names = readdirSync(home);
  expect(names).toContain("config.json");
  for (const name of names) expect([name, othersMayWrite(path.join(home, name))]).toEqual([name, false]);
});

test("a config.json already there with loose bits is narrowed", () => {
  process.umask(0o002);
  const home = path.join(scratch(), "acpmux");
  writeAcpmuxHome(home, {});
  const file = path.join(home, "config.json");
  rmSync(file);
  writeFileSync(file, "{}", { mode: 0o664 });
  expect(othersMayWrite(file)).toBe(true);
  writeAcpmuxHome(home, { defaultHarness: "codex" });
  expect(statSync(file).mode & 0o777).toBe(0o600);
});
