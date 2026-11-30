// A dev server's first minute (cmux live start, scripts/cmux-next/web-overlay.sh): no optimizer reload
// mid-load, and the warm-up finds every module a page imports.
import { describe, expect, test } from "bun:test";
import viteConfig from "../vite.config";
import { devExcludes } from "../dev-server/plugins";
import { importsOf } from "../scripts/warm-dev-server";

describe("dev server cold start", () => {
  // The optimizer's first scan does not follow a `cmux:` alias, so a page that imports one found it
  // late, re-optimized and Vite reloaded every open page, chats included, onto a cold server.
  test("every cmux: alias is kept out of the dependency optimizer", () => {
    const aliases = (viteConfig.resolve?.alias ?? []) as unknown as Array<{ find: string | RegExp }>;
    const named = aliases
      .map((alias) => alias.find)
      .filter((find): find is string => typeof find === "string" && find.startsWith("cmux:"));
    expect(named.length).toBeGreaterThan(0);
    for (const find of named) expect(devExcludes).toContain(find);
  });

  test("the warm-up follows static, dynamic and re-exported imports, not packages or URLs", () => {
    const code = [
      'import { a } from "/src/a.ts";',
      'import "/@vite/client";',
      'export * from "/src/b.ts?v=1";',
      'const c = import("/node_modules/.vite/deps/c.js");',
      'import d from "react";',
      'import e from "//cdn.example/e.js";',
    ].join("\n");
    expect(importsOf(code)).toEqual(["/src/a.ts", "/@vite/client", "/src/b.ts?v=1", "/node_modules/.vite/deps/c.js"]);
  });
});
