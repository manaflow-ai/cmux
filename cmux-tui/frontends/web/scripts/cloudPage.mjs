// The Mac app's own Cloud chat page (webviews/src/pages/cloud-studio, as build-pages-web.sh builds it),
// served to a frame of this client. The files stay as built: this unpacks them and adds the frame's
// host script. An agent writes what the page draws, so its policy runs only the page's own scripts and
// lets nothing reach the network.
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { inflateRawSync } from "node:zlib";

export const CLOUD_PAGE = "/cloud-page/";
const TYPES = {
  html: "text/html; charset=utf-8",
  js: "text/javascript; charset=utf-8",
  css: "text/css; charset=utf-8",
  json: "application/json",
  wasm: "application/wasm",
  woff2: "font/woff2",
  svg: "image/svg+xml",
  png: "image/png",
};
// The one page and what pages share; the folder it is built into holds the app's other pages too.
const FILE = /^(cloud-studio|__shared)(\/[\w@-][\w@.-]*){1,3}\.([a-z0-9]+)$/;

/** The page's document with the host script first, and the policy that lets only its own scripts run. */
export function framed(html) {
  const document = html
    .replace(
      "<head>",
      '<head>\n<script src="/cloudFrame.js"></script>\n<link rel="stylesheet" href="/cloudFrame.css" />',
    )
    .replace("initial-scale=1", "initial-scale=1, maximum-scale=1, viewport-fit=cover");
  const inline = [...document.matchAll(/<script(?: type="module")?>([\s\S]*?)<\/script>/g)].map(
    ([, code]) => `'sha256-${createHash("sha256").update(code).digest("base64")}'`,
  );
  const policy = [
    "default-src 'none'",
    // The page reads Markdown with a WebAssembly parser of its own.
    `script-src 'self' 'wasm-unsafe-eval' ${inline.join(" ")}`,
    "worker-src 'self'",
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob:",
    "font-src 'self' data:",
    "frame-ancestors 'self'",
    "base-uri 'none'",
    "form-action 'none'",
  ].join("; ");
  return { document, policy };
}

export class CloudPage {
  #held = new Map();
  constructor(dir) {
    this.dir = dir;
  }
  async #read(name) {
    const file = join(this.dir, name);
    return readFile(file).catch(async () => inflateRawSync(await readFile(`${file}.deflate`)));
  }
  /** `{body, headers}` of one file, or null. */
  async file(pathname) {
    const name = pathname.slice(CLOUD_PAGE.length);
    const type = TYPES[FILE.exec(name)?.[3]];
    if (!type) return null;
    let held = this.#held.get(name);
    if (!held) {
      const bytes = await this.#read(name).catch(() => null);
      if (!bytes) return null;
      const headers = { "Content-Type": type, "Content-Security-Policy": "default-src 'none'" };
      if (type === TYPES.html) {
        const { document, policy } = framed(bytes.toString("utf8"));
        held = { body: Buffer.from(document), headers: { ...headers, "Content-Security-Policy": policy } };
      } else held = { body: bytes, headers };
      held.tag = `"${createHash("sha256").update(held.body).digest("base64url").slice(0, 22)}"`;
      this.#held.set(name, held);
    }
    // A chunk's name holds its content's hash; the rest is asked for again each time.
    const hashed = /-[A-Z0-9]{8}\.js$/.test(name);
    const cache = hashed ? "private, max-age=31536000, immutable" : "no-cache";
    return { ...held, held, headers: { ...held.headers, "Cache-Control": cache, ETag: held.tag } };
  }
}
