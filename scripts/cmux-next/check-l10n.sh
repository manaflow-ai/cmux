#!/usr/bin/env bash
# Fails when a cmux-next string table (CmuxNext, the app's InfoPlist and CLI
# tables, and the Home transcript's CmuxMessagesLab tables) misses a supported language, has an
# empty value, or a translation's printf placeholders or line breaks differ
# from English. Tables: every CmuxNext package .xcstrings, the app's
# Resources/InfoPlist.xcstrings and the CLI table Resources/Localizable.xcstrings
# (the only one with plural variations). States `translated` and `needs_review`
# (machine translation awaiting human review) both count as present; the
# review backlog is printed per language.
# L10N_STYLE_WARN_MAX=N (CI sets it) is the warning tier for style errors (a
# missing language, an empty value, line breaks that differ): up to N of them
# are ratchet debt `::warning title=ratchet debt::` annotations and pass; more
# fail. Missing or unreadable tables, wrong shapes or states and placeholder
# mismatches always fail.
# Usage: scripts/cmux-next/check-l10n.sh [repo-root]
set -euo pipefail
root="${1:-$(git rev-parse --show-toplevel)}"
exec python3 - "$root" <<'PY'
import collections, json, multiprocessing, os, re, sys, threading

# The languages the legacy app shipped (Apple codes; README.no.md is nb).
LANGS = ("en", "ar", "bs", "da", "de", "es", "fr", "it", "ja", "km", "ko", "nb",
         "pl", "pt-BR", "ru", "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant")
STATES = {"translated", "needs_review"}
FORMAT = re.compile(
    r"%%|%(?:\d+\$)?[-+ #0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|ll|[hlLqjzt])?[diouxXfFeEgGaAcCsSp@]")
_POS_RE = re.compile(r"%(?:(\d+)\$)?(.*)")
_POS_FULLMATCH = _POS_RE.fullmatch
_FORMAT_FINDALL = FORMAT.findall


def signature(value):
    """(argument, specifier) pairs; implicit and positional forms compare equal."""
    if "%" not in value:
        return []
    tokens = _FORMAT_FINDALL(value)
    if not tokens:
        return []
    out, nxt = [], 1
    for token in tokens:
        if token == "%%":
            out.append((0, "%"))
            continue
        m = _POS_FULLMATCH(token)
        out.append((int(m[1]) if m[1] else nxt, m[2]))
        nxt += 1
    out.sort()
    return out


def forms(localization):
    """{"": unit} for a plain value, {category: unit} for plural variations, else None."""
    if "stringUnit" in localization:
        return {"": localization["stringUnit"]}
    plural = localization.get("variations", {}).get("plural")
    if isinstance(plural, dict) and plural:
        return {category: form.get("stringUnit") for category, form in plural.items()}
    return None


def _find_xcstrings(root_str, rel_dir, recursive):
    base = os.path.join(root_str, rel_dir)
    if not os.path.isdir(base):
        return []
    prefix = rel_dir + "/"
    found = []
    if recursive:
        base_len = len(base)
        for dirpath, dirnames, filenames in os.walk(base):
            sub = dirpath[base_len:].lstrip(os.sep)
            rel_prefix = (prefix + sub.replace(os.sep, "/") + "/") if sub else prefix
            for name in filenames:
                if name.endswith(".xcstrings"):
                    found.append((rel_prefix + name, os.path.join(dirpath, name)))
            for name in dirnames:
                if name.endswith(".xcstrings"):
                    found.append((rel_prefix + name, os.path.join(dirpath, name)))
    else:
        try:
            with os.scandir(base) as it:
                for entry in it:
                    if entry.name.endswith(".xcstrings"):
                        found.append((prefix + entry.name, entry.path))
        except (FileNotFoundError, NotADirectoryError):
            return []
    found.sort(key=lambda item: item[0].split("/"))
    return found


def _check_chunk(chunk):
    errors, style, review, keys = [], [], collections.Counter(), 0
    states = STATES
    langs = LANGS
    sig_fn = signature
    fmt_findall = _FORMAT_FINDALL
    for rel, abs_path in chunk:
        if not os.path.exists(abs_path):
            errors.append(f"{rel}: missing table")
            continue
        try:
            with open(abs_path, encoding="utf-8") as fh:
                strings = json.loads(fh.read())["strings"]
        except (ValueError, KeyError) as error:
            errors.append(f"{rel}: unreadable catalog ({error})")
            continue
        for key, entry in strings.items():
            keys += 1
            locs = entry.get("localizations", {})
            en_loc = locs.get("en")
            if en_loc is not None and "stringUnit" in en_loc:
                en_plain = True
                en_unit = en_loc["stringUnit"]
                en_val = en_unit.get("value") if isinstance(en_unit, dict) else None
                if isinstance(en_val, str):
                    en_plain_sig = sig_fn(en_val)
                    en_plain_nl = en_val.count("\n")
                else:
                    en_plain_sig = None
                    en_plain_nl = None
                english_forms = None
                english_meta = None
            else:
                en_plain = False
                english_forms = forms(en_loc if en_loc is not None else {})
                english_meta = {}
                if english_forms:
                    for e_form, e_unit in english_forms.items():
                        if isinstance(e_unit, dict):
                            e_val = e_unit.get("value")
                            if e_val is not None:
                                if isinstance(e_val, str):
                                    english_meta[e_form] = (e_val, sig_fn(e_val), e_val.count("\n"))
                                else:
                                    english_meta[e_form] = (e_val, None, None)
            # A plural key (only in the CLI table) keeps English's plural
            # categories in every language; each form is checked like a value.
            for lang in langs:
                loc = locs.get(lang)
                if loc is None and lang not in locs:
                    style.append(f"{rel}:{key}: missing {lang}")
                    continue
                if (en_plain or english_forms is None) and "stringUnit" in loc:
                    unit = loc["stringUnit"]
                    if unit is None:
                        style.append(f"{rel}:{key}:{lang}: empty value")
                        continue
                    val = unit.get("value", "")
                    if not (val.strip() if isinstance(val, str) else str(val).strip()):
                        style.append(f"{rel}:{key}:{lang}: empty value")
                        continue
                    state = unit.get("state")
                    if state not in states:
                        errors.append(f"{rel}:{key}:{lang}: state {state!r}")
                        continue
                    if state == "needs_review":
                        review[lang] += 1
                    if not en_plain or en_val is None or lang == "en":
                        continue
                    value = unit["value"]
                    e_sig = en_plain_sig if en_plain_sig is not None else sig_fn(en_val)
                    if sig_fn(value) != e_sig:
                        errors.append(f"{rel}:{key}:{lang}: placeholders {fmt_findall(value)} != {fmt_findall(en_val)}")
                    e_nl = en_plain_nl if en_plain_nl is not None else en_val.count("\n")
                    if value.count("\n") != e_nl:
                        style.append(f"{rel}:{key}:{lang}: line breaks differ from English")
                    continue
                lang_forms = forms(loc)
                if lang_forms is None or (en_plain and "" not in lang_forms) or (
                    english_forms and any(k not in lang_forms for k in english_forms)
                ):
                    errors.append(f"{rel}:{key}:{lang}: expected a plain stringUnit or English's plural forms")
                    continue
                for form, unit in lang_forms.items():
                    if unit is None:
                        label = f"{rel}:{key}:{lang}" + (f":{form}" if form else "")
                        style.append(f"{label}: empty value")
                        continue
                    val = unit.get("value", "")
                    if not (val.strip() if isinstance(val, str) else str(val).strip()):
                        label = f"{rel}:{key}:{lang}" + (f":{form}" if form else "")
                        style.append(f"{label}: empty value")
                        continue
                    state = unit.get("state")
                    if state not in states:
                        label = f"{rel}:{key}:{lang}" + (f":{form}" if form else "")
                        errors.append(f"{label}: state {state!r}")
                        continue
                    if state == "needs_review" and form in ("", "other"):
                        review[lang] += 1
                    if lang == "en":
                        continue
                    if en_plain:
                        if form != "" or en_val is None:
                            continue
                        english = en_val
                        e_sig = en_plain_sig if en_plain_sig is not None else sig_fn(english)
                        e_nl = en_plain_nl if en_plain_nl is not None else english.count("\n")
                    else:
                        meta = english_meta.get(form)
                        if meta is None:
                            continue
                        english, e_sig, e_nl = meta
                        if e_sig is None:
                            e_sig = sig_fn(english)
                        if e_nl is None:
                            e_nl = english.count("\n")
                    value = unit["value"]
                    if sig_fn(value) != e_sig:
                        label = f"{rel}:{key}:{lang}" + (f":{form}" if form else "")
                        errors.append(f"{label}: placeholders {fmt_findall(value)} != {fmt_findall(english)}")
                    if value.count("\n") != e_nl:
                        label = f"{rel}:{key}:{lang}" + (f":{form}" if form else "")
                        style.append(f"{label}: line breaks differ from English")
    return errors, style, review, keys


root = sys.argv[1]
tables = _find_xcstrings(root, "Packages/macOS/CmuxNext/Sources", recursive=True)
tables.append(("Resources/InfoPlist.xcstrings", os.path.join(root, "Resources/InfoPlist.xcstrings")))
# The Home transcript's tables (MessagesLab's vendored ones and cmux's own) ship in the app too.
tables += _find_xcstrings(root, "Packages/Shared/CmuxMessagesLab/Sources/MessagesLabHome/Resources", recursive=False)
tables += _find_xcstrings(root, "Packages/Shared/CmuxMessagesLab/Sources/MessagesLabSidebar/Resources", recursive=False)

workers = min(os.cpu_count() or 1, 8)
results = None
if workers > 1 and len(tables) >= 64 and threading.active_count() == 1:
    chunk_count = min(len(tables), workers * 4)
    chunk_size = (len(tables) + chunk_count - 1) // chunk_count
    chunks = [tables[i:i + chunk_size] for i in range(0, len(tables), chunk_size)]
    pool = None
    ok = False
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        results = pool.map(_check_chunk, chunks)
        ok = True
    except Exception:
        results = None
    finally:
        if pool is not None:
            try:
                if ok:
                    pool.close()
                else:
                    pool.terminate()
                pool.join()
            except BaseException:
                pass

if results is None:
    errors, style, review, keys = _check_chunk(tables)
else:
    errors, style, review, keys = [], [], collections.Counter(), 0
    for c_errors, c_style, c_review, c_keys in results:
        errors.extend(c_errors)
        style.extend(c_style)
        review.update(c_review)
        keys += c_keys

warn_max = int(os.environ.get("L10N_STYLE_WARN_MAX") or 0)
if style and len(style) <= warn_max:
    for line in style:
        print(f"::warning title=ratchet debt::{line}")
    print(f"{len(style)} style errors are ratchet debt (ceiling {warn_max})")
else:
    if style and warn_max:
        print(f"{len(style)} style errors are over the hard ceiling of {warn_max}")
    errors += style
for line in errors[:200]:
    print(line)
if len(errors) > 200:
    print(f"... {len(errors) - 200} more")
backlog = " ".join(f"{lang}={review[lang]}" for lang in LANGS if review[lang])
print(f"{len(tables)} tables, {keys} keys, {len(LANGS)} languages: {len(errors)} errors")
if backlog:
    print(f"needs_review (machine translated): {backlog}")
sys.exit(1 if errors else 0)
PY
