import { intl } from "../../ui/intl";
function isPlainFileUri(uri: string): boolean {
  const len = uri.length;
  // Require `file:///` (empty host) and avoid `file:////` host/path edge cases.
  if (len < 8 || uri.charCodeAt(7) !== 47) return false;
  if (len === 8) return true;
  if (uri.charCodeAt(8) === 47) return false;
  for (let i = 8; i < len; i += 1) {
    const c = uri.charCodeAt(i);
    if (
      c <= 0x20 ||
      c > 0x7e ||
      c === 34 || // "
      c === 35 || // #
      c === 37 || // %
      c === 60 || // <
      c === 62 || // >
      c === 63 || // ?
      c === 92 || // \
      c === 96 || // `
      c === 123 || // {
      c === 124 || // |
      c === 125 // }
    ) {
      return false;
    }
    // Reject `.` or `..` path segments so WHATWG URL normalization handles them.
    if (c === 46 && uri.charCodeAt(i - 1) === 47) {
      const next = i + 1 < len ? uri.charCodeAt(i + 1) : -1;
      if (next === -1 || next === 47) return false;
      if (next === 46) {
        const after = i + 2 < len ? uri.charCodeAt(i + 2) : -1;
        if (after === -1 || after === 47) return false;
      }
    }
  }
  return true;
}

export function attachmentPath(uri: string | undefined): string | undefined {
  if (!uri?.startsWith("file://")) return undefined;
  if (isPlainFileUri(uri)) return uri.slice(7);
  try {
    return decodeURIComponent(new URL(uri).pathname);
  } catch {
    return uri.slice(7);
  }
}

/// The size a file chip says: none for a link that names no size. A link to a file on the chat's
/// machine (attachments.ts `linkAttachment`, an image sent as the link to its original,
/// promptBudget.ts `originalLink`) has size 0 and no type until something reads it, and the sent
/// message drew that as "0 byte" beside a 92 KB screenshot (Leo, 2026-11-22: "what is this situation
/// with these attachments"). A file of known type keeps its size, 0 bytes included.
export function shownFileSize(file: { size?: number; mimeType?: string }): number | undefined {
  return file.size === undefined || (file.size === 0 && !file.mimeType) ? undefined : file.size;
}

const FILE_SIZE_UNITS = ["byte", "kilobyte", "megabyte", "gigabyte", "terabyte", "petabyte"] as const;
const FILE_SIZE_FORMAT_OPTIONS: readonly Intl.NumberFormatOptions[] = FILE_SIZE_UNITS.map((unit) => ({
  style: "unit",
  unit,
  unitDisplay: "short",
  maximumFractionDigits: 1,
}));
const LOG_1024 = Math.log(1024);

const KEY_FILE_TYPES: ReadonlySet<string> = new Set(["pem", "key", "p12", "pfx", "crt", "cer"]);
const ARCHIVE_FILE_TYPES: ReadonlySet<string> = new Set(["zip", "gz", "tgz", "tar", "7z"]);

export function fileAttachmentType(name: string): string {
  const dot = name.lastIndexOf(".");
  return (dot >= 0 ? name.slice(dot + 1) : name).toLowerCase();
}

export function isKeyFileType(type: string): boolean {
  return KEY_FILE_TYPES.has(type);
}

export function isArchiveFileType(type: string): boolean {
  return ARCHIVE_FILE_TYPES.has(type);
}

/// Splits a long filename into head + tail for middle-clipping flex layout without
/// allocating a code-point array for BMP (ASCII/Latin/CJK) filenames.
export function splitFileAttachmentName(name: string, typeLength: number): { head: string; tail: string } {
  const tailLength = Math.max(8, typeLength + 1);
  if (name.length <= tailLength + 8) return { head: name, tail: "" };
  let hasSurrogate = false;
  for (let i = 0; i < name.length; i += 1) {
    const code = name.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdfff) {
      hasSurrogate = true;
      break;
    }
  }
  if (!hasSurrogate) {
    const splitAt = name.length - tailLength;
    return { head: name.slice(0, splitAt), tail: name.slice(splitAt) };
  }
  const chars = Array.from(name);
  if (chars.length <= tailLength + 8) return { head: name, tail: "" };
  const splitAt = chars.length - tailLength;
  return { head: chars.slice(0, splitAt).join(""), tail: chars.slice(splitAt).join("") };
}

export function fileSizeLabel(size: number | undefined, language: string): string | undefined {
  if (size === undefined || !Number.isFinite(size) || size < 0) return undefined;
  const exponent = Math.min(FILE_SIZE_UNITS.length - 1, Math.max(0, Math.floor(Math.log(size || 1) / LOG_1024)));
  return intl.NumberFormat(language, FILE_SIZE_FORMAT_OPTIONS[exponent]).format(size / 1024 ** exponent);
}
