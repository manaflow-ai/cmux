// Portable value checks per row kind. The daemon is the authority; the mock provider uses
// these to behave like it, and the page uses them to refuse a bad field value before sending.
import { isPlacementMap } from "./backgroundPlacement";
import { parseThemeSpec } from "./themeSpec";
import { UI_FONT_VALIDATION } from "./fontPickerModel";
import type { Domains } from "./ops";
import type { SchemaRow } from "./schema";

const hexColor = /^#?[0-9a-f]{6}([0-9a-f]{2})?$/i;
const time = /^([01]\d|2[0-3]):[0-5]\d$/;
const host = /^(\*\.)?[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*(:\d{1,5})?$/i;
const WHITESPACE_RE = /\s/;
const SCHEME_RE = /^([a-z][a-z0-9+.-]*):/i;
const HOST_PORT_RE = /^[^/]*:\d+/;
const HTTP_ORIGIN_BAD_RE = /[\s?#@]/;
const HTTP_PREFIX_RE = /^https?:\/\//i;
const DENSITY_ID_RE = /^[a-z0-9-]+$/;
const HOST_ENDPOINT_BAD_RE = /[\s\p{Cc}]/u;
const DIGITS_RE = /^\d+$/;
const BACKDROP_PREFIX_RE = /^(system|file):\/./;
const BACKDROP_SLUG_RE = /^[a-z0-9]+(-[a-z0-9]+)*$/;
const FOLDER_PREFIX_RE = /^folder:\/./;
const SYSTEM_FILE_FOLDER_RE = /^(system|file|folder):\//;
const CLOCK_RE = /^(\d{1,2}):(\d{2})$/;
const SUN_RE = /^(dawn|sunrise|noon|sunset|dusk)(?:[+-](\d+)([mh]))?$/;
const UNPROTECTED_ROOT_RE = /^\/(Volumes|Network|net)(\/|$)/i;
const patternCache = new Map<string, RegExp>();

function compiledPattern(source: string): RegExp {
  let re = patternCache.get(source);
  if (re) patternCache.delete(source);
  else {
    re = new RegExp(source);
    if (patternCache.size >= 64) patternCache.delete(patternCache.keys().next().value!);
  }
  patternCache.set(source, re);
  return re;
}

function codePointCountExceeds(str: string, max: number): boolean {
  const len = str.length;
  if (len <= max) return false;
  let count = 0;
  for (let i = 0; i < len; i += 1) {
    const c = str.charCodeAt(i);
    if (c >= 0xd800 && c <= 0xdbff && i + 1 < len && str.charCodeAt(i + 1) >= 0xdc00 && str.charCodeAt(i + 1) <= 0xdfff)
      i += 1;
    if ((count += 1) > max) return true;
  }
  return false;
}

function isNonBlankString(item: unknown): item is string {
  return typeof item === "string" && item.trim() !== "";
}

function isBackdropMode(value: string): boolean {
  return value === "none" || value === "daily" || value === "appearance" || value === "schedule";
}

function hasSchemaChoice(choices: SchemaRow["choices"], value: string): boolean {
  if (!choices) return false;
  for (let i = 0; i < choices.length; i += 1) {
    if (choices[i]!.value === value) return true;
  }
  return false;
}

function formatSchemaChoices(choices: SchemaRow["choices"]): string {
  if (!choices || choices.length === 0) return "";
  const out: string[] = [];
  for (let i = 0; i < choices.length; i += 1) out.push(choices[i]!.value);
  return out.join(", ");
}

function formatQuotedChoices(choices: NonNullable<SchemaRow["choices"]>): string {
  const out: string[] = [];
  for (let i = 0; i < choices.length; i += 1) out.push(`"${choices[i]!.value}"`);
  return out.join(", ");
}

export function isHexColor(value: unknown): value is string {
  return typeof value === "string" && hexColor.test(value);
}

export function isHost(value: unknown): value is string {
  return typeof value === "string" && host.test(value);
}

export function isTime(value: unknown): value is string {
  return typeof value === "string" && time.test(value);
}

/** The `browser.newTabPage` rules: empty, http(s), about:, file:, or a bare host with a dot. */
export function isPageURL(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const text = value.trim();
  if (text === "") return true;
  if (WHITESPACE_RE.test(text)) return false;
  const scheme = SCHEME_RE.exec(text)?.[1]?.toLowerCase();
  if (scheme === "about" || scheme === "file") return true;
  if (scheme === "http" || scheme === "https") return hostOf(text) !== null;
  if (scheme !== undefined && !HOST_PORT_RE.test(text)) return false;
  const bare = hostOf(`https://${text}`);
  return bare !== null && bare.includes(".");
}

/**
 * An http or https address with a host and nothing else: no user info, no path other than "/",
 * no query, no fragment (Swift `SettingDescriptor.httpOrigin`, cmux-config `is_http_origin`).
 */
export function isHttpOrigin(value: unknown): value is string {
  if (typeof value !== "string" || HTTP_ORIGIN_BAD_RE.test(value) || !HTTP_PREFIX_RE.test(value)) return false;
  try {
    const url = new URL(value);
    return url.hostname !== "" && url.pathname === "/";
  } catch {
    return false;
  }
}

function hostOf(url: string): string | null {
  try {
    const host = new URL(url).hostname;
    return host === "" ? null : host;
  } catch {
    return null;
  }
}

function inRange(row: SchemaRow, value: unknown): boolean {
  const range = row.range;
  return (
    typeof value === "number" &&
    Number.isFinite(value) &&
    (range === undefined || (value >= range.min && value <= range.max))
  );
}

/** The installed families a font row takes: every family for the App Font (`domain:ui_font_family`),
 * the fixed-pitch ones for the rest. */
export function fontNames(validation: string | undefined, domains: Partial<Domains> | undefined): string[] | undefined {
  return validation === UI_FONT_VALIDATION ? domains?.ui_font_families : domains?.font_families;
}

function inDomain(list: string[] | undefined, value: unknown): boolean {
  if (typeof value !== "string" || value.trim() === "") return false;
  // With no published domain (headless host) any non-empty name passes.
  return !list || list.length === 0 || list.includes(value);
}

/** A theme name, or `light:<theme>,dark:<theme>` with each side a name (AppThemeSetting's ThemeSpec). */
function themeInDomain(list: string[] | undefined, value: unknown): boolean {
  const spec = parseThemeSpec(value);
  if (!spec) return false;
  return spec.kind === "single" ? inDomain(list, spec.name) : inDomain(list, spec.light) && inDomain(list, spec.dark);
}

/**
 * A custom search engine address (`browser.customSearchEngine.*`): empty, or a page address that
 * marks where the typed text goes with %s or {searchTerms}. The Swift rule is
 * `BrowserOmnibarSetting.isSearchTemplate`.
 */
export function isSearchTemplate(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const text = value.trim();
  if (text === "") return true;
  if (!text.includes("%s") && !text.includes("{searchTerms}")) return false;
  return isPageURL(text.replaceAll("%s", "x").replaceAll("{searchTerms}", "x"));
}

/**
 * One custom density (`appearance.customDensities`): a lowercase id, a name, and optional numbers.
 * The Swift rule is `CustomDensitiesSetting.density(from:)`.
 */
function isOptionalFiniteNumber(value: unknown): boolean {
  return value === undefined || (typeof value === "number" && Number.isFinite(value));
}

export function isCustomDensity(value: unknown): boolean {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return false;
  const entry = value as Record<string, unknown>;
  const id = entry.id;
  if (typeof id !== "string" || id.length < 1 || id.length > 64 || id.startsWith("-") || !DENSITY_ID_RE.test(id))
    return false;
  if (!isNonBlankString(entry.name)) return false;
  if (
    !isOptionalFiniteNumber(entry.level) ||
    !isOptionalFiniteNumber(entry.spacing) ||
    !isOptionalFiniteNumber(entry.fontSize)
  )
    return false;
  const tokens = entry.tokens;
  if (tokens === undefined) return true;
  if (typeof tokens !== "object" || tokens === null || Array.isArray(tokens)) return false;
  const obj = tokens as Record<string, unknown>;
  for (const key in obj) {
    if (!Object.hasOwn(obj, key)) continue;
    const token = obj[key];
    if (typeof token !== "number" || !Number.isFinite(token) || token < 0) return false;
  }
  return true;
}

/**
 * One command label item (`agentPane.display.commandLabels`): a preset name, or a rule with a label
 * and a program or pattern. The Swift rule is `CommandLabelsSetting.isItem`.
 */
export function isCommandLabel(value: unknown): boolean {
  if (typeof value === "string") return value.trim() !== "";
  if (typeof value !== "object" || value === null || Array.isArray(value)) return false;
  const rule = value as Record<string, unknown>;
  if (!isNonBlankString(rule.label)) return false;
  const program = rule.program;
  if (program !== undefined) {
    if (Array.isArray(program)) {
      if (program.length === 0) return false;
      for (let i = 0; i < program.length; i += 1) {
        if (!isNonBlankString(program[i])) return false;
      }
    } else if (!isNonBlankString(program)) {
      return false;
    }
  }
  if (rule.match !== undefined && !isNonBlankString(rule.match)) return false;
  if (rule.link !== undefined && typeof rule.link !== "string") return false;
  if (rule.icon !== undefined && typeof rule.icon !== "string") return false;
  return program !== undefined || rule.match !== undefined;
}

/** `sidebar.sections.hidden` / `order`: at most 256 distinct ids of 1 to 128 characters (`SidebarSectionIDsSetting`). */
export function isSidebarSectionIds(value: unknown): boolean {
  if (!Array.isArray(value) || value.length > 256) return false;
  const seen = new Set<string>();
  for (let i = 0; i < value.length; i += 1) {
    const id = value[i];
    if (typeof id !== "string" || id === "" || codePointCountExceeds(id, 128) || seen.has(id)) return false;
    seen.add(id);
  }
  return true;
}

/** An ssh endpoint of a host: `ssh://[user@]host[:port]`, or what ssh takes (`[user@]host`, an alias). */
export function isHostEndpoint(text: unknown): boolean {
  if (typeof text !== "string" || text === "" || text.startsWith("-") || HOST_ENDPOINT_BAD_RE.test(text)) return false;
  const scheme = text.indexOf("://");
  if (scheme < 0) return true;
  if (text.slice(0, scheme).toLowerCase() !== "ssh") return false;
  let authority = text.slice(scheme + 3);
  if (authority.endsWith("/")) authority = authority.slice(0, -1);
  if (authority.includes("/")) return false;
  const at = authority.lastIndexOf("@");
  if (at === 0) return false;
  const hostPort = at > 0 ? authority.slice(at + 1) : authority;
  let host = hostPort;
  let port: string | undefined;
  if (hostPort.startsWith("[")) {
    const close = hostPort.indexOf("]");
    if (close < 0) return false;
    host = hostPort.slice(1, close);
    const after = hostPort.slice(close + 1);
    if (after.startsWith(":")) port = after.slice(1);
    else if (after !== "") return false;
  } else {
    const colon = hostPort.lastIndexOf(":");
    if (colon >= 0) {
      host = hostPort.slice(0, colon);
      if (host.includes(":")) return false;
      port = hostPort.slice(colon + 1);
    }
  }
  if (port !== undefined && (!DIGITS_RE.test(port) || Number(port) < 1 || Number(port) > 65535)) return false;
  return host !== "" && !host.startsWith("-");
}

/**
 * One host of `machines.hosts`: a label and its ssh endpoints tried in order. The Rust rule is
 * cmux-config `hosts::host`, the Swift one `HostsSetting`; a list also needs unique labels.
 */
export function isMachineHost(value: unknown): boolean {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return false;
  const host = value as Record<string, unknown>;
  if (typeof host.label !== "string" || host.label.trim() === "" || codePointCountExceeds(host.label, 64)) return false;
  if (host.endpoints !== undefined && host.endpoint === undefined) {
    if (!Array.isArray(host.endpoints) || host.endpoints.length < 1 || host.endpoints.length > 16) return false;
    for (let i = 0; i < host.endpoints.length; i += 1) {
      if (!isHostEndpoint(host.endpoints[i])) return false;
    }
  } else if (host.endpoints === undefined && host.endpoint !== undefined) {
    if (!isHostEndpoint(host.endpoint)) return false;
  } else {
    return false;
  }
  return (
    (host.icon === undefined || typeof host.icon === "string") && (host.id === undefined || typeof host.id === "string")
  );
}

function isMachineHostList(value: unknown): boolean {
  if (!Array.isArray(value)) return false;
  const seen = new Set<string>();
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (!isMachineHost(item)) return false;
    const label = (item as { label: string }).label.trim().toLowerCase();
    if (seen.has(label)) return false;
    seen.add(label);
  }
  return true;
}

/**
 * A fixed picture (`appearance.backgroundLight` / `backgroundDark`, a Time of Day entry): a listed
 * painting or `desktop`, or a macOS wallpaper or image by absolute path; never a shuffle or none.
 * The Swift rule is `BackdropSelectionSetting.picture`; this is its portable shape.
 */
export function isBackdropPicture(value: unknown, choices?: readonly string[]): boolean {
  if (typeof value !== "string" || isBackdropMode(value)) return false;
  return (
    (choices !== undefined && choices.includes(value)) || BACKDROP_PREFIX_RE.test(value) || BACKDROP_SLUG_RE.test(value)
  );
}

function isBackdropPictureFromRow(value: unknown, choices: SchemaRow["choices"]): boolean {
  if (typeof value !== "string" || isBackdropMode(value)) return false;
  return hasSchemaChoice(choices, value) || BACKDROP_PREFIX_RE.test(value) || BACKDROP_SLUG_RE.test(value);
}

/** Rust schema/backdrop.rs `RECENTS_CAP`: how many past backgrounds `appearance.backgroundRecents` keeps. */
const BACKDROP_RECENTS_CAP = 8;

/**
 * A value `appearance.background` takes (Rust schema/backdrop.rs `is_selection`): a picture, a mode
 * (`none`, `daily`, `appearance`, `schedule`) or a folder by absolute path.
 */
function isBackdropSelection(value: unknown): boolean {
  if (typeof value !== "string") return false;
  return isBackdropMode(value) || FOLDER_PREFIX_RE.test(value) || isBackdropPicture(value);
}

/** A Time of Day time: `H:MM` / `HH:MM`, or a sun event with an optional `±Nm` (≤1440) / `±Nh` (≤24) offset. */
export function isBackdropTime(key: string): boolean {
  const clock = CLOCK_RE.exec(key);
  if (clock) return Number(clock[1]) < 24 && Number(clock[2]) < 60;
  const sun = SUN_RE.exec(key);
  if (!sun) return false;
  return sun[2] === undefined || Number(sun[2]) <= (sun[3] === "m" ? 1440 : 24);
}

/** `appearance.backgroundLocation`: `LAT,LON`, latitude -90...90 and longitude -180...180. */
export function isBackdropLocation(value: unknown): boolean {
  if (typeof value !== "string") return false;
  const comma = value.indexOf(",");
  if (comma < 0 || value.indexOf(",", comma + 1) >= 0) return false;
  const latStr = value.slice(0, comma).trim();
  if (latStr === "") return false;
  const lat = Number(latStr);
  if (!Number.isFinite(lat) || lat < -90 || lat > 90) return false;
  const lonStr = value.slice(comma + 1).trim();
  if (lonStr === "") return false;
  const lon = Number(lonStr);
  return Number.isFinite(lon) && lon >= -180 && lon <= 180;
}

const isFolderBackdrop = (text: unknown): boolean => typeof text === "string" && FOLDER_PREFIX_RE.test(text);

const BACKDROP_MEMORY_MEMBER: Record<string, (text: unknown) => boolean> = {
  rotate: (text) => text === "daily" || isFolderBackdrop(text),
  folder: isFolderBackdrop,
  off: (text) => text === "none" || isBackdropPicture(text),
};

/** Returns null when `value` is valid for `row`, otherwise a short English reason. */
export function validate(row: SchemaRow, value: unknown, domains?: Partial<Domains>): string | null {
  const validation = row.validation;
  if (validation !== undefined) {
    switch (validation) {
      case "domain:backdrop_selection":
        // A listed painting, Shuffle Paintings, a shuffled folder, or a macOS wallpaper by absolute path (each Mac has its own set).
        if (
          typeof value === "string" &&
          (hasSchemaChoice(row.choices, value) || value === "daily" || SYSTEM_FILE_FOLDER_RE.test(value))
        )
          return null;
        return "expected none, daily, a listed painting, system:<absolute path>, file:<absolute path> or folder:<absolute path>";
      case "domain:backdrop_picture":
        return isBackdropPictureFromRow(value, row.choices)
          ? null
          : "expected desktop, a listed painting, system:<absolute path> or file:<absolute path>";
      case "domain:backdrop_pictures": {
        // Rust schema/accepts.rs `BackdropPictures`: a list of fixed pictures (`appearance.paneArt.*`).
        if (Array.isArray(value)) {
          let ok = true;
          for (let i = 0; i < value.length; i += 1) {
            if (!isBackdropPicture(value[i])) {
              ok = false;
              break;
            }
          }
          if (ok) return null;
        }
        return "expected a list of pictures: desktop, a listed painting, system:<absolute path> or file:<absolute path>";
      }
      case "domain:backdrop_recents": {
        // Rust schema/backdrop.rs `is_recents`: at most RECENTS_CAP distinct background values, newest first.
        if (Array.isArray(value) && value.length <= BACKDROP_RECENTS_CAP) {
          let ok = true;
          for (let i = 0; i < value.length; i += 1) {
            const item = value[i];
            if (!isBackdropSelection(item)) {
              ok = false;
              break;
            }
            for (let j = 0; j < i; j += 1) {
              if (value[j] === item) {
                ok = false;
                break;
              }
            }
            if (!ok) break;
          }
          if (ok) return null;
        }
        return `expected at most ${BACKDROP_RECENTS_CAP} distinct backgrounds`;
      }
      case "domain:backdrop_schedule": {
        if (typeof value === "object" && value !== null && !Array.isArray(value)) {
          const obj = value as Record<string, unknown>;
          let ok = true;
          for (const key in obj) {
            if (!Object.hasOwn(obj, key)) continue;
            if (!isBackdropTime(key) || !isBackdropPicture(obj[key])) {
              ok = false;
              break;
            }
          }
          if (ok) return null;
        }
        return 'expected {"07:00" | "sunset-30m": picture, ...}';
      }
      case "domain:backdrop_placement":
        return isPlacementMap(value)
          ? null
          : 'expected {"<picture>": "fill | fit | center | stretch[ X Y[ ZOOM]]", ...}';
      case "domain:backdrop_memory": {
        if (typeof value === "object" && value !== null && !Array.isArray(value)) {
          const obj = value as Record<string, unknown>;
          let ok = true;
          for (const name in obj) {
            if (!Object.hasOwn(obj, name)) continue;
            if (!Object.hasOwn(BACKDROP_MEMORY_MEMBER, name) || !BACKDROP_MEMORY_MEMBER[name]!(obj[name])) {
              ok = false;
              break;
            }
          }
          if (ok) return null;
        }
        return 'expected {"rotate": daily | folder:<path>, "folder": folder:<path>, "off": none | picture}';
      }
      case "domain:backdrop_location":
        return isBackdropLocation(value) ? null : "expected LAT,LON such as 37.77,-122.42";
      case "domain:custom_densities": {
        if (Array.isArray(value)) {
          let ok = true;
          for (let i = 0; i < value.length; i += 1) {
            if (!isCustomDensity(value[i])) {
              ok = false;
              break;
            }
          }
          if (ok) return null;
        }
        return "expected a list of densities, each with a lowercase id and a name";
      }
      case "domain:command_labels": {
        if (Array.isArray(value)) {
          let ok = true;
          for (let i = 0; i < value.length; i += 1) {
            if (!isCommandLabel(value[i])) {
              ok = false;
              break;
            }
          }
          if (ok) return null;
        }
        return "expected a list of preset names and rules, each with a label and a program or match";
      }
      case "domain:hosts":
        return isMachineHostList(value) ? null : "expected a list of hosts, each with a unique label and ssh endpoints";
      case "domain:app_id":
        // The manifest's own id pattern, which the export carries on the row.
        return typeof value === "string" && row.pattern !== undefined && compiledPattern(row.pattern).test(value)
          ? null
          : "expected an app id, publisher/name in lowercase letters, digits and -";
      case "domain:sidebar_section_ids":
        return isSidebarSectionIds(value) ? null : "expected a list of at most 256 distinct section ids";
      case "domain:search_template":
        return isSearchTemplate(value) ? null : "expected a web address with %s or {searchTerms}, or empty";
    }
  }
  switch (row.kind) {
    case "toggle":
      return typeof value === "boolean" ? null : "expected true or false";
    case "choice":
      return typeof value === "string" && hasSchemaChoice(row.choices, value)
        ? null
        : `expected one of ${formatSchemaChoices(row.choices)}`;
    case "choice_or_number":
      if (typeof value === "string" && hasSchemaChoice(row.choices, value)) return null;
      return inRange(row, value)
        ? null
        : `expected one of ${formatSchemaChoices(row.choices)} or a number from ${row.range?.min} to ${row.range?.max}`;
    case "choice_or_url": {
      if (typeof value === "string" && hasSchemaChoice(row.choices, value)) return null;
      const key = row.url_key ?? "url";
      if (typeof value === "object" && value !== null && !Array.isArray(value)) {
        const obj = value as Record<string, unknown>;
        let count = 0;
        let onlyKey: string | undefined;
        for (const k in obj) {
          if (!Object.hasOwn(obj, k)) continue;
          count += 1;
          onlyKey = k;
          if (count > 1) break;
        }
        if (count === 1 && onlyKey === key && isHttpOrigin(obj[key])) return null;
      }
      return `expected one of ${formatSchemaChoices(row.choices)} or {"${key}": "http(s)://host[:port]"}`;
    }
    case "number":
      return inRange(row, value) ? null : `expected a number from ${row.range?.min} to ${row.range?.max}`;
    case "color":
      return isHexColor(value) ? null : "expected a color #RRGGBB or #RRGGBBAA";
    case "url":
      return isPageURL(value) ? null : "expected an http(s), about: or file: address";
    case "host_list": {
      if (Array.isArray(value)) {
        let ok = true;
        for (let i = 0; i < value.length; i += 1) {
          if (!isHost(value[i])) {
            ok = false;
            break;
          }
        }
        if (ok) return null;
      }
      return "expected a list of host names";
    }
    case "folder_list": {
      if (row.key === "agents.chats.roots") {
        // Full home/TCC/symlink validation belongs to the native host; this is the portable shape.
        if (Array.isArray(value)) {
          let ok = true;
          for (let i = 0; i < value.length; i += 1) {
            const item = value[i];
            if (typeof item !== "string" || !item.startsWith("/") || item === "/" || UNPROTECTED_ROOT_RE.test(item)) {
              ok = false;
              break;
            }
          }
          if (ok) return null;
        }
        return "expected absolute, unprotected chat folder paths";
      }
      if (Array.isArray(value)) {
        let ok = true;
        for (let i = 0; i < value.length; i += 1) {
          const item = value[i];
          if (typeof item !== "string" || (!item.startsWith("/") && !item.startsWith("~/"))) {
            ok = false;
            break;
          }
        }
        if (ok) return null;
      }
      return "expected a list of absolute or ~/ folder paths";
    }
    case "time_range": {
      const range = value as { start?: unknown; end?: unknown } | null;
      return typeof range === "object" && range !== null && isTime(range.start) && isTime(range.end)
        ? null
        : "expected {start, end} times HH:MM";
    }
    case "theme":
      // A theme row's default is a keyword (appearance.appTheme: followTerminal), not a theme.
      if (row.default !== null && value === row.default) return null;
      return themeInDomain(domains?.themes, value) ? null : "unknown theme";
    case "font_family":
      return inDomain(fontNames(row.validation, domains), value) ? null : "unknown font family";
    case "text":
      return typeof value === "string" ? null : "expected text";
    case "sound":
      return inDomain(domains?.sounds, value) ? null : "unknown sound";
    case "number_list": {
      if (Array.isArray(value)) {
        let ok = true;
        for (let i = 0; i < value.length; i += 1) {
          if (!inRange(row, value[i])) {
            ok = false;
            break;
          }
        }
        if (ok) return null;
      }
      return `expected a list of numbers from ${row.range?.min} to ${row.range?.max}`;
    }
    case "string_map": {
      if (typeof value === "object" && value !== null && !Array.isArray(value)) {
        const obj = value as Record<string, unknown>;
        let ok = true;
        for (const k in obj) {
          if (!Object.hasOwn(obj, k)) continue;
          if (typeof obj[k] !== "string") {
            ok = false;
            break;
          }
        }
        if (ok) return null;
      }
      return "expected an object of strings";
    }
    case "sound_rules": {
      if (typeof value === "object" && value !== null && !Array.isArray(value)) {
        const obj = value as Record<string, unknown>;
        let ok = true;
        for (const k in obj) {
          if (!Object.hasOwn(obj, k)) continue;
          const item = obj[k];
          if (typeof item !== "string" && (typeof item !== "object" || item === null || Array.isArray(item))) {
            ok = false;
            break;
          }
        }
        if (ok) return null;
      }
      return "expected an object of sound rules";
    }
    case "string_list": {
      if (row.choices) {
        if (Array.isArray(value)) {
          let ok = true;
          for (let i = 0; i < value.length; i += 1) {
            const item = value[i];
            if (typeof item !== "string" || !hasSchemaChoice(row.choices, item)) {
              ok = false;
              break;
            }
          }
          if (ok) return null;
        }
        return `expected a list of ${formatQuotedChoices(row.choices)}`;
      }
      if (Array.isArray(value)) {
        let ok = true;
        for (let i = 0; i < value.length; i += 1) {
          const item = value[i];
          if (typeof item !== "string" || item.length === 0) {
            ok = false;
            break;
          }
        }
        if (ok) return null;
      }
      return "expected a list of non-empty strings";
    }
    case "json":
      // The top-level type only, as the app: the daemon checks the shape and the row's domain
      // (the sidebar row reducer's bounds) and its refusal says where (`accepted.problems`).
      if (row.shape?.type === "object") {
        return typeof value === "object" && value !== null && !Array.isArray(value) ? null : "expected an object";
      }
      return Array.isArray(value) ? null : "expected a list";
  }
}
