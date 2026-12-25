// The agent pane's site table (chunks/frame-sites.js): for each script the bundle writes, where each
// source file's code starts, so `cmux app chat perf` can name the file behind a release build's stack
// position (src/agent-session/acpmux/frameOwners.ts). bundle.mjs --frame-sites builds the pane with
// external source maps, calls `writeFrameSites`, and deletes the maps: they never ship. The table
// holds only paths under webviews/, package names and `build:` paths (code the build itself wrote,
// named from the output's parent, so no temp directory reaches it and a rebuild writes the same
// bytes), and the page imports it only once a capture has ended.
import { readFile, rm, writeFile } from "node:fs/promises";
import path from "node:path";

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const B64_DIGIT = new Int8Array(128).fill(-1);
for (let i = 0; i < B64.length; i += 1) B64_DIGIT[B64.charCodeAt(i)] = i;

/**
 * A source map source as the table names it: a path under webviews/, `node_modules/<package>`, or
 * `build:<path under buildRoot>` for a file outside webviews/ (a chunk the build wrote to its temp
 * directory), so the table's bytes do not depend on where the build ran.
 */
export function siteSource(source, mapDir, webviewsRoot, buildRoot) {
  if (/^[a-z][\w+.-]*:/i.test(source) && !source.startsWith("file:")) return source;
  const absolute = path.resolve(mapDir, source.replace(/^file:\/\//, ""));
  const relative = path.relative(webviewsRoot, absolute).split(path.sep).join("/");
  const packaged = /(?:^|\/)node_modules\/((?:@[^/]+\/)?[^/]+)(?!.*\/node_modules\/)/.exec(relative);
  if (packaged) return `node_modules/${packaged[1]}`;
  if (buildRoot && (relative === ".." || relative.startsWith("../"))) {
    return `build:${path.relative(buildRoot, absolute).split(path.sep).join("/")}`;
  }
  return relative;
}

/**
 * Where each source's code starts in one generated script, as [line, column, source] triples
 * (0-based, in order), from its source map; consecutive code from one source is one entry.
 */
export function boundaries(map, toSource, sources, sharedIndex) {
  const index = sharedIndex ?? new Map(sources.map((name, at) => [name, at]));
  const named = map.sources.map((source) => {
    const name = toSource(source);
    let at = index.get(name);
    if (at === undefined) {
      at = sources.length;
      index.set(name, at);
      sources.push(name);
    }
    return at;
  });

  const marks = [];
  const mappings = map.mappings;
  const len = mappings.length;
  let lineIndex = 0;
  let column = 0;
  let source = 0;
  let last = -1;
  let pos = 0;

  while (pos < len) {
    const code = mappings.charCodeAt(pos);
    if (code === 59) {
      // ";" -> next generated line
      lineIndex += 1;
      column = 0;
      pos += 1;
      continue;
    }
    if (code === 44) {
      // "," -> empty segment
      pos += 1;
      continue;
    }

    // Decode VLQ fields directly for this segment (no split/array allocations).
    let fieldCount = 0;
    let colDelta = 0;
    let srcDelta = 0;
    let shift = 0;
    let value = 0;
    while (pos < len) {
      const ch = mappings.charCodeAt(pos);
      if (ch === 44 || ch === 59) break;
      const digit = ch < 128 ? B64_DIGIT[ch] : -1;
      if (digit < 0) throw new Error(`frame sites: bad source map character ${mappings[pos]}`);
      pos += 1;
      value += (digit & 31) << shift;
      if (digit & 32) {
        shift += 5;
      } else {
        const signed = value & 1 ? -(value >>> 1) : value >>> 1;
        if (fieldCount === 0) colDelta = signed;
        else if (fieldCount === 1) srcDelta = signed;
        fieldCount += 1;
        shift = 0;
        value = 0;
      }
    }

    column += colDelta;
    if (fieldCount < 4) continue;
    source += srcDelta;
    const at = named[source];
    if (at === last) continue;
    last = at;
    marks.push(lineIndex, column, at);
  }
  return marks;
}

/**
 * Reads each `<script>.map` beside the scripts in `outputs` (paths relative to `outdir`), writes the
 * table to `file` as an ES module, and deletes the maps.
 */
async function mapBounded(items, limit, fn) {
  const results = Array.from({ length: items.length });
  let next = 0;
  const width = Math.max(1, Math.min(limit, items.length));
  await Promise.all(
    Array.from({ length: width }, async () => {
      while (next < items.length) {
        const idx = next;
        next += 1;
        results[idx] = await fn(items[idx], idx);
      }
    }),
  );
  return results;
}

const IO_CONCURRENCY = 64;

export async function writeFrameSites({ outdir, outputs, file, webviewsRoot }) {
  const resolvedOutdir = path.resolve(outdir);
  const buildRoot = path.dirname(resolvedOutdir);

  // Read all .map files with bounded concurrency (avoids EMFILE on macOS default ulimit -n 256),
  // then process in exact `outputs` order so `sources` indices and `files` keys are deterministic.
  const entries = await mapBounded(outputs, IO_CONCURRENCY, async (output) => {
    const script = path.resolve(outdir, output);
    const mapFile = `${script}.map`;
    if (!script.endsWith(".js")) {
      await rm(mapFile, { force: true });
      return null;
    }
    try {
      const raw = await readFile(mapFile, "utf8");
      return { script, mapFile, map: JSON.parse(raw) };
    } catch {
      return null;
    }
  });

  const sources = [];
  const sourceIndex = new Map();
  const files = {};
  const toDelete = [];

  for (const entry of entries) {
    if (!entry) continue;
    const mapDir = path.dirname(entry.mapFile);
    const key = path.relative(outdir, entry.script).split(path.sep).join("/");
    files[key] = boundaries(
      entry.map,
      (source) => siteSource(source, mapDir, webviewsRoot, buildRoot),
      sources,
      sourceIndex,
    );
    toDelete.push(entry.mapFile);
  }

  await Promise.all([
    writeFile(file, `export default ${JSON.stringify({ sources, files })};\n`),
    mapBounded(toDelete, IO_CONCURRENCY, (mapFile) => rm(mapFile, { force: true })),
  ]);
  return { sources: sources.length, files: Object.keys(files).length };
}
