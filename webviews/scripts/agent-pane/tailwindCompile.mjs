// Compiles a Tailwind entry (`tailwind.css`: theme and utilities, no Preflight) over the classes
// its sources use, outside Vite: the app builds bundle with esbuild and concatenate raw CSS. The
// sources are the entry's own `@source` lines; an entry without any (`source(none)` and no
// `@source`) scans its own folder and the shared UI (src/ui), the agent pane's rule.
import { readFileSync } from "node:fs";
import path from "node:path";
import { compile } from "@tailwindcss/node";
import { Scanner } from "@tailwindcss/oxide";
import { writeDesignScale } from "../pages/gen-design-scale.mjs";

export async function compileTailwind(entry) {
  // Every entry imports ui/theme.generated.css, build output of gen-design-scale.mjs: make it here too,
  // so a bundle build outside gen-strings.mjs never reads a missing or stale theme.
  writeDesignScale({ log: () => {} });
  const base = path.dirname(entry);
  const compiler = await compile(readFileSync(entry, "utf8"), { base, onDependency: () => {} });
  const declared = Array.isArray(compiler.sources) ? compiler.sources : [];
  const sources = declared.length
    ? declared
    : [base, path.resolve(base, "../../ui")].map((root) => ({ base: root, pattern: "**/*.{ts,tsx}", negated: false }));
  const css = compiler.build(new Scanner({ sources }).scan());
  if (!css.includes("@layer utilities")) throw new Error(`tailwind: ${entry} compiled no utilities layer`);
  return css;
}

/**
 * esbuild plugin that compiles imported `tailwind.css` entries and memoizes each entry path in
 * `cache` for the lifetime of the plugin instance, avoiding redundant Oxide scans when a build
 * runs multiple esbuild passes (for example `scripts/pages/bundle.mjs` across 35 pages).
 */
export function createTailwindPlugin({ cache = new Map(), compiler = compileTailwind } = {}) {
  return {
    name: "cmux-tailwind",
    setup(build) {
      build.onLoad({ filter: /[\\/]tailwind\.css$/ }, async (args) => {
        const key = path.resolve(args.path);
        let pending = cache.get(key);
        if (!pending) {
          pending = Promise.resolve()
            .then(() => compiler(args.path))
            .catch((err) => {
              cache.delete(key);
              throw err;
            });
          cache.set(key, pending);
        }
        return {
          contents: await pending,
          loader: "css",
        };
      });
    },
  };
}

/** esbuild: an imported `tailwind.css` is compiled, so `import "./tailwind.css"` works in both builds. */
export const tailwindPlugin = {
  name: "cmux-tailwind",
  setup(build) {
    build.onLoad({ filter: /[\\/]tailwind\.css$/ }, async (args) => ({
      contents: await compileTailwind(args.path),
      loader: "css",
    }));
  },
};
