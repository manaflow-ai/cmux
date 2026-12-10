import { resolve } from "node:path";

// The web app as the production server serves it: one code-split, minified build of
// apps/web/index.html, made in memory on the first page request and kept for the life of the
// process. Chunks have content-hashed names, so they are cached for a year; the page shell is
// revalidated on every load. Development uses Bun's HTML import with hot reload instead
// (server.ts).

export const WEB_ENTRY = resolve(import.meta.dir, "../../../apps/web/index.html");
export const ASSET_PREFIX = "/_app/";

export type WebAsset = { body: Uint8Array<ArrayBuffer>; gzip: Uint8Array<ArrayBuffer> | null; type: string };
export type WebBuild = {
  /** The page shell, with a preload for every chunk the first paint needs. */
  index: WebAsset;
  /** The same shell for a thread's address, which also names the chat view's chunks. */
  thread: WebAsset;
  /** By URL path (`/_app/chunk-….js`). */
  assets: Map<string, WebAsset>;
};

/** A string only the chat view's chunk has (apps/web/src/pages/thread.tsx). */
const CHAT_MARK = "cloud-ts:history-paint";

let built: Promise<WebBuild> | null = null;

/** The build, made once per process. A failed build is tried again on the next request. */
export function webBuild(): Promise<WebBuild> {
  return (built ??= build().catch((e) => {
    built = null;
    throw e;
  }));
}

const asset = (body: Uint8Array<ArrayBuffer>, type: string): WebAsset => ({ body, gzip: body.length > 1024 ? Bun.gzipSync(body) : null, type });

async function build(): Promise<WebBuild> {
  const r = await Bun.build({
    entrypoints: [WEB_ENTRY],
    splitting: true,
    minify: true,
    target: "browser",
    publicPath: ASSET_PREFIX,
    define: { "process.env.NODE_ENV": '"production"' },
  });
  if (!r.success) throw new Error(`web build failed:\n${r.logs.join("\n")}`);
  const assets = new Map<string, WebAsset>();
  let html = "";
  for (const o of r.outputs) {
    const name = o.path.replace(/^\.\//, "");
    if (name.endsWith(".html")) html = await o.text();
    else assets.set(ASSET_PREFIX + name, asset(new Uint8Array(await o.arrayBuffer()), o.type));
  }
  if (!html) throw new Error("web build made no page");
  // The entry script imports shared chunks: name them in the page, so the browser fetches them
  // with the entry instead of after parsing it.
  const text = (path: string) => new TextDecoder().decode(assets.get(path)?.body);
  const importsOf = (path: string) => [...text(path).matchAll(/(?:\bfrom|\bimport)\s*"\.\/([\w.-]+\.js)"/g)].map((m) => ASSET_PREFIX + m[1]).filter((p) => assets.has(p));
  const page = (paths: string[]) =>
    asset(
      new TextEncoder().encode(html.replace("</head>", `${[...new Set(paths)].map((p) => `<link rel="modulepreload" crossorigin href="${p}">`).join("")}</head>`)) as Uint8Array<ArrayBuffer>,
      "text/html;charset=utf-8",
    );
  const entry = /<script[^>]+src="([^"]+)"/.exec(html)?.[1];
  const first = entry ? importsOf(entry) : [];
  // The chat view is a chunk of its own; a page opened at a thread's address needs it at once.
  const chat = [...assets.keys()].find((p) => p.endsWith(".js") && p !== entry && text(p).includes(CHAT_MARK));
  return { index: page(first), thread: page(chat ? [...first, chat, ...importsOf(chat)] : first), assets };
}

/** Answers with an asset, gzipped when the client takes it. */
export function serveAsset(req: Request, a: WebAsset, cache: string): Response {
  const headers: Record<string, string> = { "content-type": a.type, "cache-control": cache, vary: "accept-encoding" };
  if (a.gzip && /\bgzip\b/.test(req.headers.get("accept-encoding") ?? "")) {
    headers["content-encoding"] = "gzip";
    return new Response(a.gzip, { headers });
  }
  return new Response(a.body, { headers });
}

const PAGE = /^\/($|t\/|app\/|app$)/;

/** The web app's answer for a GET, or null when the path is not the app's. */
export async function serveWeb(req: Request, pathname: string): Promise<Response | null> {
  if (req.method !== "GET" && req.method !== "HEAD") return null;
  if (pathname.startsWith(ASSET_PREFIX)) {
    const a = (await webBuild()).assets.get(pathname);
    return a ? serveAsset(req, a, "public, max-age=31536000, immutable") : null;
  }
  if (!PAGE.test(pathname)) return null;
  const b = await webBuild();
  return serveAsset(req, pathname.startsWith("/t/") ? b.thread : b.index, "no-cache");
}
