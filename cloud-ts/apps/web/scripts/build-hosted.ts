import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import type { BunPlugin } from "bun";

// The hosted web app as static files, for a host that serves them and the API from one origin:
//
//   bun apps/web/scripts/build-hosted.ts [--out DIR]     (default: cloud-ts/out/web-hosted)
//
//   index.html         for `/` and for every path that is no file (the app routes in the page); revalidate it
//   assets/<hashed>    cache for good
//
// The build fails when its page would break the policy it is made for (CSP), so a change that
// adds an inline script or another host does not wait for a browser to find it.

export const HOSTED_ENTRY = resolve(import.meta.dir, "../hosted.html");
export const HOSTED_OUT = resolve(import.meta.dir, "../../../out/web-hosted");

/** The policy the host sends with the page. */
export const CSP =
  "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data: blob:; font-src 'self'; worker-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'";

export type HostedFile = { path: string; type: string; bytes: Uint8Array<ArrayBuffer> };

const noCredential: BunPlugin = {
  name: "hosted-no-credential",
  setup(build) {
    build.onResolve({ filter: /\/credential\.ts$/ }, () => ({ path: resolve(import.meta.dir, "../src/hosted/credential.ts") }));
  },
};
/** What makes the sources the hosted app: the mode (src/mode.ts), and no code about credentials. */
export const HOSTED_MODE = { define: { CLOUD_WEB_HOSTED: "true" }, plugins: [noCredential] };

/** What in the page itself the policy would refuse, in words. */
export async function refusedByPolicy(html: string, files: HostedFile[]): Promise<string[]> {
  const bad: string[] = [];
  const own = new Set(files.map((f) => `/${f.path}`));
  const load = (what: string, url: string | null) => {
    if (!url || !own.has(url)) bad.push(`${what} loads ${url}, which is not a file of this build`);
  };
  await new HTMLRewriter()
    .on("*", {
      element(e) {
        for (const [name] of e.attributes) if (/^on/i.test(name)) bad.push(`<${e.tagName}> has the inline handler ${name}`);
        if (e.tagName === "base" || e.tagName === "iframe" || e.tagName === "object") bad.push(`the page has <${e.tagName}>`);
        if (e.tagName === "link") load("a link", e.getAttribute("href"));
        if (e.tagName === "script") {
          if (e.getAttribute("src") === null) bad.push("the page has an inline script");
          else load("a script", e.getAttribute("src"));
        }
      },
    })
    .transform(new Response(html))
    .text();
  const text = (f: HostedFile) => new TextDecoder().decode(f.bytes);
  for (const f of files) {
    if (f.path.endsWith(".js") && /\bnew Function\(|(?<![\w.$])eval\(/.test(text(f))) bad.push(`${f.path} makes code from text`);
    if (f.path.endsWith(".css") && /@import|url\(\s*["']?(?:https?:)?\/\//.test(text(f))) bad.push(`${f.path} loads from another host`);
  }
  return bad;
}

export async function buildHosted(): Promise<HostedFile[]> {
  const r = await Bun.build({
    entrypoints: [HOSTED_ENTRY],
    splitting: true,
    minify: true,
    target: "browser",
    publicPath: "/",
    naming: { entry: "[name].[ext]", chunk: "assets/[name]-[hash].[ext]", asset: "assets/[name]-[hash].[ext]" },
    plugins: HOSTED_MODE.plugins,
    define: { "process.env.NODE_ENV": '"production"', ...HOSTED_MODE.define },
  });
  if (!r.success) throw new Error(`the hosted web build failed:\n${r.logs.join("\n")}`);
  const files: HostedFile[] = [];
  for (const o of r.outputs) {
    const name = o.path.replace(/^\.?\//, "");
    files.push({ path: name === "hosted.html" ? "index.html" : name, type: o.type, bytes: new Uint8Array(await o.arrayBuffer()) });
  }
  const page = files.find((f) => f.path === "index.html");
  if (!page) throw new Error("the hosted web build made no page");
  const loose = files.filter((f) => f !== page && !f.path.startsWith("assets/")).map((f) => `${f.path} is outside assets/`);
  const bad = [...loose, ...(await refusedByPolicy(new TextDecoder().decode(page.bytes), files))];
  if (bad.length) throw new Error(`the hosted web build does not fit its policy:\n${bad.join("\n")}`);
  return files;
}

if (import.meta.main) {
  const at = process.argv.indexOf("--out");
  const out = at > 0 ? resolve(process.argv[at + 1] ?? "") : HOSTED_OUT;
  if (at > 0 && !process.argv[at + 1]) throw new Error("--out needs a folder");
  const files = await buildHosted();
  // Only what this script made goes: the page and its assets.
  rmSync(resolve(out, "assets"), { recursive: true, force: true });
  for (const f of files) {
    const path = resolve(out, f.path);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, f.bytes);
    console.log(`${(f.bytes.length / 1024).toFixed(1).padStart(8)} KiB  ${f.path}`);
  }
  console.log(out);
}
