#!/usr/bin/env python3
"""Read the mobile xcstrings catalogs and generate Android resources.

The source catalog and key determine the Android name, so a translation
update never changes the Kotlin identifier. Skip unassigned ambiguous English phrases,
platform-specific copy and entries that need an explicit plural conversion.
"""

from __future__ import annotations

import argparse
import json
import os
import re
from collections import Counter, defaultdict
from pathlib import Path
from xml.sax.saxutils import escape


# All modules ship these locales. AgentChat and Voice also carry 12 others.
LOCALES = ("en", "de", "fr", "ar", "es", "zh-Hant", "zh-Hans", "ko", "ja")
ADDITIONAL = ("bs", "da", "it", "km", "nb", "pl", "pt-BR", "ru", "th", "tr", "uk", "vi")
# Use script qualifiers so that e.g. Hong Kong gets Traditional Chinese too.
QUALIFIERS = {"zh-Hant": "b+zh+Hant", "zh-Hans": "b+zh+Hans", "pt-BR": "pt-rBR"}
FORMAT = re.compile(r"%(?:%|(?:([1-9][0-9]*)\$)?(@|lld|d|s))")
APPLE_ONLY = re.compile(r"\b(?:iPhones?|iPads?|iOS|App Store|Apple ID|Face ID|Touch ID)\b")


# These Kotlin call sites selected a specific catalog key before another
# surface acquired the same English label. Preserve that module's translations.
EXPLICIT_OWNERS = {
    ("AgentChat", "mobile.agentChat.menu.copyLink"),
    ("Chief", "mobile.chief.colors.automatic"),
    ("Design", "recovery.retry"),
    ("Model", "mobile.presence.offline"),
    ("Settings", "mobile.diagnostics.share"),
    ("Settings", "mobile.signOut.confirm.cancel"),
    ("Voice", "chiefLive.button.send"),
}


def _unit(entry: dict, locale: str) -> str | None:
    unit = entry.get("localizations", {}).get(locale, {})
    if "variations" in unit or "substitutions" in unit:
        return None
    value = unit.get("stringUnit", {}).get("value")
    return value if isinstance(value, str) and value else None


def _convert(value: str) -> tuple[str, tuple[tuple[int, str], ...]] | None:
    """Translate the mobile printf subset and retain the argument number and type."""
    fields = []
    result = []
    numbered = None
    cursor = 0
    while (start := value.find("%", cursor)) != -1:
        result.append(value[cursor:start])
        match = FORMAT.match(value, start)
        if not match:
            return None
        cursor = match.end()
        if match[0] == "%%":
            result.append("%%")
            continue
        if numbered is not None and numbered != bool(match[1]):
            return None
        numbered = bool(match[1])
        index = int(match[1]) if numbered else len(fields) + 1
        kind = "s" if match[2] in ("@", "s") else "d"
        fields.append((index, kind))
        result.append(f"%{index}${kind}")
    # A gap, a duplicate index or an escaped percent without a format call
    # needs explicit treatment by the caller.
    if sorted(i for i, _ in fields) != list(range(1, len(fields) + 1)):
        return None
    if not fields and "%" in value:
        return None
    result.append(value[cursor:])
    return "".join(result), tuple(sorted(fields))


def _android_escape(value: str) -> str:
    # Double quotes retain leading/trailing and repeated spaces in AAPT2.
    table = {ord("\\"): r"\\", ord('"'): r'\"', ord("'"): r"\'",
             ord("\n"): r"\n", ord("\r"): r"\r", ord("\t"): r"\t"}
    return '"' + escape(value.translate(table)) + '"'


def _resource_name(module: str, key: str) -> str:
    return re.sub(r"[^a-zA-Z0-9]+", "_", f"ios_{module}_{key}").rstrip("_").lower()


def collect(root: Path) -> tuple[list[dict], dict[str, int]]:
    """Resolve explicit catalog owners, otherwise require a unique English phrase."""
    entries = []
    for path in sorted(root.glob("*/Resources/Localizable.xcstrings")):
        module = path.parents[1].name.removeprefix("CmuxMobile")
        data = json.loads(path.read_text(encoding="utf-8"))
        if data["sourceLanguage"] != "en":
            raise ValueError(f"Expected English source strings in {path}")
        for key, entry in sorted(data["strings"].items()):
            entries.append((module, key, entry, _unit(entry, "en")))
    if not entries:
        raise ValueError(f"No iOS mobile string catalogs under {root}")

    owners = Counter(english for _, _, _, english in entries)
    names = set()
    rows = []
    skipped = Counter()
    for module, key, entry, english in entries:
        if not english:
            skipped["variant_or_missing_english"] += 1
            continue
        if owners[english] != 1 and (module, key) not in EXPLICIT_OWNERS:
            skipped["ambiguous"] += 1
            continue
        if APPLE_ONLY.search(english):
            skipped["platform_specific"] += 1
            continue
        converted = _convert(english)
        if converted is None:
            skipped["unsafe_format"] += 1
            continue
        values = {"en": converted[0]}
        for locale in LOCALES[1:] + ADDITIONAL:
            value = _unit(entry, locale)
            if not value and locale in ADDITIONAL:
                continue
            localized = _convert(value) if value else None
            if localized is None or localized[1] != converted[1]:
                skipped["missing_or_incompatible_translation"] += 1
                break
            values[locale] = localized[0]
        else:
            name = _resource_name(module, key)
            if name in names:
                raise ValueError(f"Two iOS keys produce Android resource {name}")
            names.add(name)
            rows.append(dict(module=module, key=key, english=english, name=name, values=values))
    return rows, skipped


_IOS_RESOURCE_RE = re.compile(r"\bR\.string\.(ios_[a-z0-9_]+)\b")
_SKIP_KT_DIRS = frozenset({".git", ".gradle", "build"})


def _iter_kt_files(root: Path) -> list[tuple[str, Path]]:
    found: list[tuple[str, Path]] = []
    stack = [(str(root), "")]
    while stack:
        current, rel_prefix = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in _SKIP_KT_DIRS:
                                next_rel = f"{rel_prefix}/{name}" if rel_prefix else name
                                stack.append((entry.path, next_rel))
                        elif name.endswith(".kt") and entry.is_file(follow_symlinks=True):
                            rel = f"{rel_prefix}/{name}" if rel_prefix else name
                            found.append((rel, Path(entry.path)))
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort(key=lambda item: item[0])
    return found


def _scan_android_kt(
    android_root: Path | None, resources: set[str]
) -> tuple[dict[str, list[dict[str, str | int]]], set[str]]:
    sites: dict[str, list[dict[str, str | int]]] = defaultdict(list)
    referenced: set[str] = set()
    if android_root is None or not android_root.exists():
        return {}, referenced
    findall = _IOS_RESOURCE_RE.findall
    for relative, path in _iter_kt_files(android_root):
        try:
            raw = path.read_bytes()
        except OSError:
            continue
        if b"R.string.ios_" not in raw:
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        for line_number, line in enumerate(text.splitlines(), 1):
            if "R.string.ios_" not in line:
                continue
            for resource in findall(line):
                referenced.add(resource)
                if resource in resources:
                    sites[resource].append({"file": relative, "line": line_number})
    return dict(sorted(sites.items())), referenced


def android_call_sites(android_root: Path | None, resources: set[str]) -> dict[str, list[dict[str, str | int]]]:
    """Return real Kotlin call sites for generated resources.

    The bridge names remain ``ios_<module>_<key>``. Keeping this report tied to
    the importer catches stale references without translating route IDs, protocol
    fields, or demo-only labels.
    """
    sites, _ = _scan_android_kt(android_root, resources)
    return sites


def write_report(report: Path, rows: list[dict], skipped: Counter, android_root: Path | None) -> None:
    resources = {row["name"] for row in rows}
    call_sites, referenced = _scan_android_kt(android_root, resources)
    payload = {
        "generated": len(rows),
        "skipped": dict(sorted(skipped.items())),
        "resources": sorted(resources),
        "android_call_sites": call_sites,
        "android_call_site_count": sum(len(sites) for sites in call_sites.values()),
        "unresolved_android_resources": sorted(referenced - resources),
    }
    report.parent.mkdir(parents=True, exist_ok=True)
    report.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def write(rows: list[dict], output: Path) -> None:
    stale = set(output.glob("values*/ios_strings.xml"))
    for locale in LOCALES + ADDITIONAL:
        qualifier = QUALIFIERS.get(locale, locale)
        directory = output / ("values" if locale == "en" else f"values-{qualifier}")
        target = directory / "ios_strings.xml"
        entries = [
            f'    <string name="{row["name"]}">{_android_escape(row["values"][locale])}</string>'
            for row in rows if locale in row["values"]
        ]
        if not entries:
            target.unlink(missing_ok=True)
            continue
        directory.mkdir(parents=True, exist_ok=True)
        lines = ['<?xml version="1.0" encoding="utf-8"?>', "<resources>", *entries, "</resources>", ""]
        target.write_text("\n".join(lines), encoding="utf-8")
        stale.discard(target)
    for target in stale:
        target.unlink(missing_ok=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ios-root", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--report", type=Path, help="write generated-resource and Android call-site metadata")
    parser.add_argument("--android-root", type=Path, help="Kotlin source root used by --report")
    args = parser.parse_args()
    rows, skipped = collect(args.ios_root)
    write(rows, args.output)
    if args.report:
        write_report(args.report, rows, skipped, args.android_root)
    print(json.dumps({"generated": len(rows), "skipped": dict(skipped)}, sort_keys=True))


if __name__ == "__main__":
    main()
