#!/usr/bin/env python3
"""Read the mobile xcstrings catalogs and generate Android resources.

The source catalog and key determine the Android name, so a translation
update never changes the Kotlin identifier. Skip ambiguous English phrases,
platform-specific copy and entries that need an explicit plural conversion.
"""

from __future__ import annotations

import argparse
import json
import re
from collections import Counter
from pathlib import Path
from xml.sax.saxutils import escape


# All modules ship these locales. AgentChat and Voice also carry 12 others.
LOCALES = ("en", "de", "fr", "ar", "es", "zh-Hant", "zh-Hans", "ko", "ja")
ADDITIONAL = ("bs", "da", "it", "km", "nb", "pl", "pt-BR", "ru", "th", "tr", "uk", "vi")
# Use script qualifiers so that e.g. Hong Kong gets Traditional Chinese too.
QUALIFIERS = {"zh-Hant": "b+zh+Hant", "zh-Hans": "b+zh+Hans", "pt-BR": "pt-rBR"}
FORMAT = re.compile(r"%(?:%|(?:([1-9][0-9]*)\$)?(@|lld|d|s))")
APPLE_ONLY = re.compile(r"\b(?:iPhones?|iPads?|iOS|App Store|Apple ID|Face ID|Touch ID)\b")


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
    """Map only English phrases with a single owner across all the modules."""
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
        if owners[english] != 1:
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
    args = parser.parse_args()
    rows, skipped = collect(args.ios_root)
    write(rows, args.output)
    print(json.dumps({"generated": len(rows), "skipped": skipped}, sort_keys=True))


if __name__ == "__main__":
    main()
