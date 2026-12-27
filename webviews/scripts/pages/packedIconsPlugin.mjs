// Stores cmuxIcons.json raw-deflated inside the pages bundle (CMUX-570, app size).
//
// `sidebar-chats` is kept unpacked by pack-pages.mjs (--keep sidebar-chats) for fast first paint,
// so any chunk it imports statically stays plain on disk. Because it statically imports
// `icons/cmuxIcons.json` (~420 KiB), that shared chunk shipped uncompressed (~412 KiB APFS blocks)
// even though CmuxNextIcons already stores `cmux-icons.json.deflate` (~64 KiB).
//
// Packing `cmuxIcons.json` here with the same raw-DEFLATE + base64 + `unpackJson` runtime that
// `packedShikiPlugin` already bundles shrinks that unpacked shared chunk to ~87 KiB (~-320 KiB APFS
// blocks) with zero changes to `webviews/src/**` or `agent-pane` (where `pane.js` is already
// raw-deflated on disk by `pack-webviews-chunks.py`).
import { readFile } from "node:fs/promises";
import { deflateRawSync, inflateRawSync } from "node:zlib";
import { UNPACK_MODULE } from "../packed-shiki-data.mjs";

export const PACKED_ICONS_JSON = /(?:^|\/)icons\/cmuxIcons\.json$/;

export function packIconsJsonModule(source, id = "cmuxIcons.json") {
  const parsed = JSON.parse(source);
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed) || !parsed.icons) {
    throw new Error(`cmux-packed-icons: ${id} does not hold an icon pack object`);
  }
  const data = JSON.stringify(parsed);
  const packed = deflateRawSync(Buffer.from(data, "utf8"), { level: 9 }).toString("base64");
  if (inflateRawSync(Buffer.from(packed, "base64")).toString("utf8") !== data) {
    throw new Error(`cmux-packed-icons: ${id} failed deflate round-trip verification`);
  }
  return `import { unpackJson } from ${JSON.stringify(UNPACK_MODULE)};
export default unpackJson(${JSON.stringify(packed)});
`;
}

export const packedIconsPlugin = {
  name: "cmux-packed-icons",
  setup(build) {
    build.onLoad({ filter: PACKED_ICONS_JSON }, async (args) => {
      if (args.path.replaceAll("\\", "/").includes("/node_modules/")) return undefined;
      const text = await readFile(args.path, "utf8");
      return { contents: packIconsJsonModule(text, args.path), loader: "js" };
    });
  },
};
