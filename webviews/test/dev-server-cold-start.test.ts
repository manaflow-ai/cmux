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

  // Its deadline's timer kept bun alive after a warm-up done in 0.4 s, so `cmux app try .` always waited
  // the whole --timeout-s (240 s by default) before the copy was pointed at the dev server.
  test("the warm-up exits once compiled, not at its deadline", async () => {
    const server = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch: (request) =>
        new URL(request.url).pathname === "/src/entry.ts"
          ? new Response('import "/src/leaf.ts";')
          : new Response("export const leaf = 1;"),
    });
    try {
      const started = Date.now();
      const warm = Bun.spawn(
        [
          process.execPath,
          new URL("../scripts/warm-dev-server.ts", import.meta.url).pathname,
          `http://127.0.0.1:${server.port}`,
          "--timeout-s",
          "60",
          "/src/entry.ts",
        ],
        { stdout: "pipe", stderr: "pipe" },
      );
      const code = await warm.exited;
      expect(await new Response(warm.stdout).text()).toContain("compiled 2 modules");
      expect(code).toBe(0);
      expect(Date.now() - started).toBeLessThan(20_000);
    } finally {
      server.stop(true);
    }
  }, 30_000);
});
