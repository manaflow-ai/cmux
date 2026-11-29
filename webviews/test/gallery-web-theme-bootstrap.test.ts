// The gallery runs WebTheme.bootstrapScript as the app does (dev-server/galleryHost.ts): it reads the
// core's `BOOTSTRAP_SCRIPT` (cmux-design-core src/theme/web/scripts.rs), a Rust raw string, so a
// backslash in it is the one backslash the app's script holds. The color transition's rgba parser
// (cx-3rf4z) writes its regular expression with `\(`; when the reader refused it every gallery page
// answered 500.
import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import vm from "node:vm";
import { readWebThemeBootstrap } from "../dev-server/galleryHost";

const rawString = (body: string, hashes = "##") => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "web-theme-"));
  const file = path.join(dir, "scripts.rs");
  fs.writeFileSync(file, `pub const BOOTSTRAP_SCRIPT: &str = r${hashes}"${body}"${hashes};\n\npub fn other() {}\n`);
  return file;
};

describe("readWebThemeBootstrap", () => {
  test("the app's script parses as JavaScript", () => {
    const script = readWebThemeBootstrap();
    expect(script.startsWith("(function () {")).toBe(true);
    expect(() => new vm.Script(script)).not.toThrow();
  });

  test("a backslash is one backslash", () => {
    const script = readWebThemeBootstrap(rawString(String.raw`var rgba = /^rgba?\(\s*([\d.]+)\)$/;`));
    expect(script).toBe(String.raw`var rgba = /^rgba?\(\s*([\d.]+)\)$/;`);
    const rgba = vm.runInNewContext(`${script}; rgba`) as RegExp;
    expect(rgba.exec("rgb(12)")?.[1]).toBe("12");
  });

  test("a quote inside the raw string does not end it", () => {
    const body = `var root = 'html[data-x="' + mode + '"]';`;
    expect(readWebThemeBootstrap(rawString(body))).toBe(body);
    expect(readWebThemeBootstrap(rawString(body, "#"))).toBe(body);
  });

  test("a file without the constant stops the reader", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "web-theme-"));
    const file = path.join(dir, "scripts.rs");
    fs.writeFileSync(file, "pub fn other() {}\n");
    expect(() => readWebThemeBootstrap(file)).toThrow(/BOOTSTRAP_SCRIPT/);
  });
});
