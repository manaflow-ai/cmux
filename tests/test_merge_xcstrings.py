#!/usr/bin/env python3
"""Contracts for the .xcstrings git merge driver.

The driver must merge disjoint key additions (the common case) and must refuse
to resolve a key that both sides changed differently, so a real disagreement
reaches the author as a visible diff3 conflict.
"""

import json
import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DRIVER = ROOT / "scripts" / "merge-xcstrings.py"


def load_driver():
    spec = importlib.util.spec_from_file_location("merge_xcstrings", DRIVER)
    driver = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(driver)
    return driver


def unit(value):
    return {"localizations": {"en": {"stringUnit": {"state": "translated", "value": value}}}}


def localized_unit(values):
    return {
        "localizations": {
            language: {"stringUnit": {"state": "translated", "value": value}}
            for language, value in values.items()
        }
    }


def catalog(strings):
    return {"sourceLanguage": "en", "strings": strings, "version": "1.0"}


def render(document):
    return json.dumps(document, ensure_ascii=False, indent=2) + "\n"


def run(base, ours, theirs, marker_size=None):
    with tempfile.TemporaryDirectory() as directory:
        paths = {}
        for name, document in (("O", base), ("A", ours), ("B", theirs)):
            path = Path(directory) / f"{name}.json"
            path.write_text(document if isinstance(document, str) else render(document), encoding="utf-8")
            paths[name] = path
        command = [
            sys.executable,
            str(DRIVER),
            str(paths["O"]),
            str(paths["A"]),
            str(paths["B"]),
            "Localizable.xcstrings",
        ]
        if marker_size is not None:
            command.append(str(marker_size))
        result = subprocess.run(
            command,
            capture_output=True,
            text=True,
        )
        merged = paths["A"].read_text(encoding="utf-8")
        return result.returncode, merged, result.stderr


def assert_conflict_preserves(merged, *values, marker_size=7):
    assert f"{'<' * marker_size} ours" in merged
    assert f"{'|' * marker_size} base" in merged
    assert f"{'=' * marker_size}\n" in merged
    assert f"{'>' * marker_size} theirs" in merged
    for value in values:
        assert value in merged, value


def conflict_regions(text):
    lines = text.splitlines()
    starts = [index for index, line in enumerate(lines) if line.startswith("<<<<<<<")]
    ends = [index for index, line in enumerate(lines) if line.startswith(">>>>>>>")]
    assert len(starts) == len(ends), (starts, ends)
    return ["\n".join(lines[start : end + 1]) for start, end in zip(starts, ends)]


def run_with_patched_merge(result):
    driver = load_driver()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        base_path = root / "O"
        ours_path = root / "A"
        theirs_path = root / "B"
        base_path.write_text(render(catalog({})), encoding="utf-8")
        ours_path.write_text(render(catalog({"a": unit("ours")})), encoding="utf-8")
        theirs_path.write_text(render(catalog({"a": unit("theirs")})), encoding="utf-8")
        original = driver.merge_catalog_text
        driver.merge_catalog_text = lambda *_: result
        try:
            code = driver.main(
                [
                    str(DRIVER),
                    str(base_path),
                    str(ours_path),
                    str(theirs_path),
                    "Localizable.xcstrings",
                ]
            )
        finally:
            driver.merge_catalog_text = original
        return code, ours_path.read_text(encoding="utf-8")


def test_disjoint_additions_merge():
    base = catalog({"a": unit("A")})
    ours = catalog({"a": unit("A"), "b": unit("B")})
    theirs = catalog({"a": unit("A"), "c": unit("C")})
    code, merged, _ = run(base, ours, theirs)
    assert code == 0, "disjoint additions must merge"
    document = json.loads(merged)
    assert list(document["strings"]) == ["a", "b", "c"]


def test_theirs_only_keys_keep_their_place_in_theirs():
    """A key only theirs added lands where theirs has it, not at the end.

    Merging the base into a pull request (ours is the PR, theirs the base) used
    to append the base's new keys after all of ours. Squashing the PR then moved
    those keys in the base: d0119cd7dec moved 111 keys of webviews' acpmux catalog
    to its end, and every later merge reordered more of it.
    """
    base = catalog({"a": unit("A"), "b": unit("B"), "c": unit("C")})
    ours = catalog({"a": unit("A"), "x": unit("X"), "b": unit("B"), "c": unit("C")})
    theirs = catalog({"a": unit("A"), "b": unit("B"), "m": unit("M"), "n": unit("N"), "c": unit("C")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert list(json.loads(merged)["strings"]) == ["a", "x", "b", "m", "n", "c"]


def test_theirs_only_keys_at_the_start_stay_first():
    base = catalog({"a": unit("A"), "b": unit("B")})
    ours = catalog({"a": unit("A"), "b": unit("B"), "y": unit("Y")})
    theirs = catalog({"z": unit("Z"), "a": unit("A"), "b": unit("B")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert list(json.loads(merged)["strings"]) == ["z", "a", "b", "y"]


def test_theirs_only_key_skips_a_neighbour_ours_deleted():
    base = catalog({"a": unit("A"), "b": unit("B"), "c": unit("C")})
    ours = catalog({"a": unit("A"), "c": unit("C")})
    theirs = catalog({"a": unit("A"), "m": unit("M"), "b": unit("B"), "c": unit("C")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert list(json.loads(merged)["strings"]) == ["a", "m", "c"]


def test_merging_the_base_in_leaves_the_base_order_alone():
    """The squash of a PR that merged its base in differs from the base only by the PR's keys."""
    base = catalog({key: unit(key) for key in "abcdef"})
    pull_request = catalog({key: unit(key) for key in "abpcdef"})
    newer_base = catalog({key: unit(key) for key in "abcqdreft"})
    code, merged, stderr = run(base, pull_request, newer_base)
    assert code == 0, stderr
    merged_keys = list(json.loads(merged)["strings"])
    assert [key for key in merged_keys if key != "p"] == list(newer_base["strings"])


def test_a_reorder_in_theirs_survives_the_merge():
    """A base that reordered the catalog keeps its order when it is merged in.

    cmux#48267: the base tip had reordered a 1030-key catalog; the lane merged
    the base in, this driver assembled every shared key in ours' order, and the
    result matched neither parent. Every check passed -- only `base...HEAD`
    showed the 23,644-line rewrite, and a per-commit `--stat` hid it.
    """
    base = catalog({key: unit(key) for key in "abcd"})
    ours = catalog({key: unit(key) for key in "abcd"})
    theirs = catalog({key: unit(key) for key in "cdab"})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert list(json.loads(merged)["strings"]) == ["c", "d", "a", "b"]


def test_a_reorder_in_theirs_keeps_our_added_key():
    """Following theirs' order still places a key only ours has by its neighbour."""
    base = catalog({key: unit(key) for key in "abcd"})
    ours = catalog({key: unit(key) for key in "abpcd"})
    theirs = catalog({key: unit(key) for key in "cdab"})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    merged_keys = list(json.loads(merged)["strings"])
    assert [key for key in merged_keys if key != "p"] == ["c", "d", "a", "b"]
    assert merged_keys.index("p") + 1 == merged_keys.index("c"), merged_keys


def test_our_own_reorder_is_kept():
    """Ours reordering the catalog is ours to keep: the merge does not undo it."""
    base = catalog({key: unit(key) for key in "abcd"})
    ours = catalog({key: unit(key) for key in "dcba"})
    theirs = catalog({key: unit(key) for key in "abcd"})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert list(json.loads(merged)["strings"]) == ["d", "c", "b", "a"]


def test_both_sides_reordering_keeps_ours():
    """With both orders changed there is no order to restore: ours wins, as before."""
    base = catalog({key: unit(key) for key in "abcd"})
    ours = catalog({key: unit(key) for key in "badc"})
    theirs = catalog({key: unit(key) for key in "cdab"})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert list(json.loads(merged)["strings"]) == ["b", "a", "d", "c"]


def test_theirs_only_additions_are_not_a_reorder():
    """Keys only theirs added leave the shared order alone, so ours still wins."""
    base = catalog({key: unit(key) for key in "abc"})
    ours = catalog({key: unit(key) for key in "acb"})
    theirs = catalog({key: unit(key) for key in "amboc"})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    merged_keys = list(json.loads(merged)["strings"])
    assert [key for key in merged_keys if key not in "mo"] == ["a", "c", "b"]
    assert set("mo") <= set(merged_keys), merged_keys


def test_theirs_only_top_level_keys_are_appended():
    base = catalog({"a": unit("A")})
    ours = catalog({"a": unit("A")})
    theirs = catalog({"a": unit("A")})
    theirs["metadata"] = {"owner": "theirs"}
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    document = json.loads(merged)
    assert list(document) == ["sourceLanguage", "strings", "version", "metadata"]
    assert document["metadata"] == {"owner": "theirs"}


def test_top_level_divergence_is_reported():
    base = catalog({"a": unit("A")})
    ours = catalog({"a": unit("A")})
    ours["version"] = "2.0"
    theirs = catalog({"a": unit("A")})
    theirs["version"] = "3.0"
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1
    assert "catalog.version" in stderr, stderr
    assert_conflict_preserves(merged, '"version": "2.0"', '"version": "3.0"')
    assert any('"version"' in region for region in conflict_regions(merged))


def test_same_key_same_value_is_not_a_conflict():
    base = catalog({"a": unit("old")})
    ours = catalog({"a": unit("new")})
    theirs = catalog({"a": unit("new")})
    code, merged, _ = run(base, ours, theirs)
    assert code == 0
    assert json.loads(merged)["strings"]["a"] == unit("new")


def test_same_key_diverging_materializes_a_conflict():
    base = catalog({"a": unit("old")})
    ours = catalog({"a": unit("ours")})
    theirs = catalog({"a": unit("theirs")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1, "a real disagreement must not be resolved silently"
    assert "strings.a" in stderr, stderr
    assert_conflict_preserves(merged, '"value": "ours"', '"value": "theirs"')


def test_multiple_conflict_hunks_keep_untouched_keys_outside_conflicts():
    base = catalog({"k1": unit("base-1"), "k2": unit("untouched"), "k3": unit("base-3")})
    ours = catalog({"k1": unit("ours-1"), "k2": unit("untouched"), "k3": unit("ours-3")})
    theirs = catalog({"k1": unit("theirs-1"), "k2": unit("untouched"), "k3": unit("theirs-3")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1, stderr
    lines = merged.splitlines()
    starts = [index for index, line in enumerate(lines) if line.startswith("<<<<<<<")]
    ends = [index for index, line in enumerate(lines) if line.startswith(">>>>>>>")]
    assert len(starts) == len(ends) == 2
    for start, end in zip(starts, ends):
        assert '"value": "untouched"' not in "\n".join(lines[start : end + 1])
    assert merged.count('"value": "untouched"') == 1


def test_each_reported_key_is_inside_a_conflict_region():
    base = catalog(
        {
            "shared": localized_unit(
                {
                    "en": "base-en",
                    "ru": "base-ru",
                    "fr": "base-fr",
                    "de": "base-de",
                    "es": "base-es",
                    "it": "base-it",
                    "ja": "base-ja",
                    "ko": "base-ko",
                    "pt": "base-pt",
                    "zh": "base-zh",
                }
            )
        }
    )
    ours = catalog(
        {
            "shared": localized_unit(
                {
                    "en": "ours-en",
                    "ru": "base-ru",
                    "fr": "base-fr",
                    "de": "base-de",
                    "es": "base-es",
                    "it": "base-it",
                    "ja": "base-ja",
                    "ko": "base-ko",
                    "pt": "base-pt",
                    "zh": "base-zh",
                }
            ),
            "ours-only": unit("ours"),
        }
    )
    theirs = catalog(
        {
            "shared": localized_unit(
                {
                    "en": "base-en",
                    "ru": "theirs-ru",
                    "fr": "base-fr",
                    "de": "base-de",
                    "es": "base-es",
                    "it": "base-it",
                    "ja": "base-ja",
                    "ko": "base-ko",
                    "pt": "base-pt",
                    "zh": "base-zh",
                }
            ),
            "theirs-only": unit("theirs"),
        }
    )
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1, stderr
    report = stderr.split("materializing a conflict: ", 1)[1].strip()
    regions = conflict_regions(merged)
    for name in report.split(", "):
        key = name.split(".", 1)[1]
        assert any(f'"{key}"' in region for region in regions), (name, merged)


def test_key_conflicts_preserve_clean_key_merges_and_formatting():
    base = catalog({"shared": unit("base"), "untouched": unit("keep")})
    ours = render(catalog({"shared": unit("ours"), "untouched": unit("keep"), "ours-only": unit("ours-new")}))
    theirs = json.dumps(
        catalog({"shared": unit("theirs"), "untouched": unit("keep"), "theirs-only": unit("theirs-new")}),
        indent=4,
    )
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1, stderr
    regions = conflict_regions(merged)
    assert len(regions) == 1
    for key in ("untouched", "ours-only", "theirs-only"):
        assert all(json.dumps(key) not in region for region in regions)
        assert merged.count(json.dumps(key) + ":") == 1
    driver = load_driver()
    # "untouched" keeps theirs' text: only theirs rewrote it (indent 4), and a one-sided change wins.
    for source, key in ((theirs, "untouched"), (ours, "ours-only"), (theirs, "theirs-only")):
        top = driver.Layout(source, source.index("{"))
        strings = driver.Layout(source, top.spans["strings"][1])
        assert strings.blocks[key] in merged


def test_pure_catalog_merge_never_materializes_conflicts():
    driver = load_driver()
    base = render(catalog({"shared": unit("base")}))
    ours = render(catalog({"shared": unit("ours"), "ours-only": unit("ours-new")}))
    theirs = render(catalog({"shared": unit("theirs"), "theirs-only": unit("theirs-new")}))
    merged, conflicts, planned = driver.merge_catalog_text(base, ours, theirs)
    assert conflicts == ["strings.shared"]
    assert list(json.loads(merged)["strings"]) == planned
    assert not conflict_regions(merged)


def test_git_marker_size_is_used_for_materialized_conflicts():
    base = catalog({"a": unit("old")})
    ours = catalog({"a": unit("ours")})
    theirs = catalog({"a": unit("theirs")})
    code, merged, _ = run(base, ours, theirs, marker_size=11)
    assert code == 1
    assert_conflict_preserves(merged, '"value": "ours"', '"value": "theirs"', marker_size=11)


def test_one_sided_delete_applies():
    base = catalog({"a": unit("A"), "b": unit("B")})
    ours = catalog({"a": unit("A"), "b": unit("B")})
    theirs = catalog({"a": unit("A")})
    code, merged, _ = run(base, ours, theirs)
    assert code == 0
    assert set(json.loads(merged)["strings"]) == {"a"}


def test_delete_versus_modify_conflicts():
    base = catalog({"a": unit("A")})
    ours = catalog({"a": unit("changed")})
    theirs = catalog({})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1, stderr
    assert_conflict_preserves(merged, '"value": "changed"')
    assert '"a"' in merged


def test_non_canonical_input_merges_without_reformatting():
    """Branches routinely carry a different catalog style from main. The driver
    must merge them anyway, and must not rewrite either side's formatting."""
    base = catalog({"a": unit("A")})
    ours = json.dumps(catalog({"a": unit("A"), "b": unit("B")}), indent=4)
    theirs = catalog({"a": unit("A"), "c": unit("C")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert set(json.loads(merged)["strings"]) == {"a", "b", "c"}
    assert '\n        "a"' in merged, "our four-space layout must survive"


def test_xcode_spaced_style_is_preserved():
    """Xcode writes `"key" : value`. Merging must not collapse that spacing."""
    base = catalog({"a": unit("A")})
    ours = render(catalog({"a": unit("A"), "b": unit("B")})).replace('": ', '" : ')
    theirs = catalog({"a": unit("A"), "c": unit("C")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert set(json.loads(merged)["strings"]) == {"a", "b", "c"}
    assert '"sourceLanguage" : "en"' in merged, "our spacing must survive"


def test_key_text_comes_verbatim_from_the_side_that_supplied_it():
    """A key theirs changed arrives with theirs' bytes; ours' keys keep ours'."""
    base = catalog({"a": unit("A"), "b": unit("B")})
    ours = render(catalog({"a": unit("A"), "b": unit("ours-b")}))
    theirs = json.dumps(catalog({"a": unit("theirs-a"), "b": unit("B")}), indent=4)
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    strings = json.loads(merged)["strings"]
    assert strings["a"] == unit("theirs-a"), "theirs' change to a must win"
    assert strings["b"] == unit("ours-b"), "our change to b must win"


def test_bool_and_int_are_different_edits():
    # Python treats True == 1, so a type change must still count as an edit.
    base = catalog({"a": {"shouldTranslate": 1}})
    ours = catalog({"a": {"shouldTranslate": True}})
    theirs = catalog({"a": {"shouldTranslate": 0}})
    code, _, stderr = run(base, ours, theirs)
    assert code == 1, "both sides changed a; the driver must defer"
    assert "strings.a" in stderr, stderr
    code, merged, _ = run(base, ours, base)
    assert code == 0
    assert json.loads(merged)["strings"]["a"] == {"shouldTranslate": True}


def test_unparseable_input_falls_back():
    code, merged, stderr = run(catalog({}), "{not json", catalog({"a": unit("theirs")}))
    assert code == 1
    assert "cannot parse" in stderr, stderr
    assert_conflict_preserves(merged, "{not json", '"value": "theirs"')


def test_existing_markers_use_a_longer_outer_conflict_marker():
    base = catalog({})
    ours = "<<<<<<< embedded\n{not json\n"
    theirs = catalog({"a": unit("theirs")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1
    assert "cannot parse" in stderr, stderr
    assert merged.startswith("<<<<<<<< ours\n")
    assert "<<<<<<< embedded\n" in merged
    marker_runs = [
        len(line) - len(line.lstrip("<"))
        for line in merged.splitlines()
        if line.startswith("<")
    ]
    assert max(marker_runs) > 7


def test_non_utf8_input_materializes_a_byte_conflict():
    driver = load_driver()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        base_path = root / "O"
        ours_path = root / "A"
        theirs_path = root / "B"
        base_path.write_bytes(render(catalog({})).encode())
        ours_path.write_bytes(b"{\xff\n")
        theirs_path.write_bytes(render(catalog({"a": unit("theirs")})).encode())
        code = driver.main(
            [
                str(DRIVER),
                str(base_path),
                str(ours_path),
                str(theirs_path),
                "Localizable.xcstrings",
            ]
        )
        merged = ours_path.read_bytes()
    assert code == 1
    assert merged.startswith(b"<<<<<<< ours\n")
    assert b"\xff" in merged
    assert b'"value": "theirs"' in merged


def test_explicit_text_conflict_contains_all_sections():
    driver = load_driver()
    merged = driver.explicit_conflict("BASE section", "OURS section", "THEIRS section", 9)
    assert merged.startswith("<<<<<<<<< ours\n")
    assert merged.split("||||||||| base\n", 1)[0].endswith("OURS section\n")
    assert merged.split("||||||||| base\n", 1)[1].split("=========\n", 1)[0] == "BASE section\n"
    assert merged.split("=========\n", 1)[1].split(">>>>>>>>> theirs\n", 1)[0] == "THEIRS section\n"


def test_explicit_byte_conflict_contains_all_sections():
    driver = load_driver()
    merged = driver.explicit_conflict_bytes(b"BASE \xfe", b"OURS \xff", b"THEIRS \xfd", 9)
    assert merged.split(b"||||||||| base\n", 1)[0].endswith(b"OURS \xff\n")
    assert merged.split(b"||||||||| base\n", 1)[1].split(b"=========\n", 1)[0] == b"BASE \xfe\n"
    assert merged.split(b"=========\n", 1)[1].split(b">>>>>>>>> theirs\n", 1)[0] == b"THEIRS \xfd\n"


def test_invalid_catalog_shape_materializes_a_conflict():
    base = catalog({})
    ours = catalog({"a": unit("ours")})
    theirs = render({"sourceLanguage": "en", "strings": [], "version": "1.0"})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 1
    assert "cannot merge" in stderr, stderr
    assert_conflict_preserves(merged, '"value": "ours"', '"strings": []')


def test_invalid_assembled_json_materializes_a_conflict():
    code, merged = run_with_patched_merge(("{not json", [], ["a"]))
    assert code == 1
    assert_conflict_preserves(merged, '"value": "ours"', '"value": "theirs"')


def test_unexpected_merged_key_set_materializes_a_conflict():
    merged = render(catalog({"a": unit("merged")}))
    code, output = run_with_patched_merge((merged, [], ["not-a"]))
    assert code == 1
    assert_conflict_preserves(output, '"value": "ours"', '"value": "theirs"')


def test_every_refusal_preserves_theirs_in_the_output():
    cases = [
        (
            catalog({"a": unit("old")}),
            catalog({"a": unit("ours")}),
            catalog({"a": unit("theirs")}),
            '"value": "theirs"',
        ),
        (catalog({}), "{not json", catalog({"a": unit("theirs")}), '"value": "theirs"'),
        (
            catalog({}),
            catalog({"a": unit("ours")}),
            render({"sourceLanguage": "en", "strings": [], "version": "1.0"}),
            '"strings": []',
        ),
    ]
    for base, ours, theirs, expected in cases:
        code, merged, _ = run(base, ours, theirs)
        assert code == 1
        assert expected in merged
        assert "<<<<<<<" in merged

    for result in (("{not json", [], ["a"]), (render(catalog({})), [], ["not-a"])):
        code, merged = run_with_patched_merge(result)
        assert code == 1
        assert '"value": "theirs"' in merged
        assert "<<<<<<<" in merged


def test_utf8_bom_falls_back_to_a_conflict():
    for bom_side in ("A", "B"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            paths = {name: root / name for name in ("O", "A", "B")}
            for name, value in (("O", "old"), ("A", "ours"), ("B", "theirs")):
                prefix = b"\xef\xbb\xbf" if name == bom_side else b""
                paths[name].write_bytes(prefix + render(catalog({"a": unit(value)})).encode())
            result = subprocess.run(
                [sys.executable, str(DRIVER), *(str(paths[name]) for name in ("O", "A", "B")), "Localizable.xcstrings"],
                capture_output=True,
            )
            merged = paths["A"].read_bytes()
        assert result.returncode == 1
        assert b"\xef\xbb\xbf" in merged
        assert b'"value": "old"' in merged
        assert b'"value": "ours"' in merged
        assert b'"value": "theirs"' in merged


def test_a_refusal_that_cannot_render_blanks_the_result():
    """The one fail-open left: exit 1 with %A byte-identical to ours.

    git marks the path unmerged either way, but a file with no markers reads as
    "no disagreement here" and gets staged, which is the bug this driver exists
    to kill. If the conflict cannot be rendered at all, %A must still stop
    being ours.
    """
    driver = load_driver()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        base_path, ours_path, theirs_path = (root / "O", root / "A", root / "B")
        base_path.write_text(render(catalog({"a": unit("old")})), encoding="utf-8")
        ours_path.write_text(render(catalog({"a": unit("ours")})), encoding="utf-8")
        theirs_path.write_text(render(catalog({"a": unit("theirs")})), encoding="utf-8")
        before = ours_path.read_text(encoding="utf-8")

        def explode(*_args, **_kwargs):
            raise RuntimeError("no git here")

        original = driver.conflict_text
        driver.conflict_text = explode
        try:
            code = driver.main(
                [str(DRIVER), str(base_path), str(ours_path), str(theirs_path), "Localizable.xcstrings"]
            )
        finally:
            driver.conflict_text = original
        after = ours_path.read_text(encoding="utf-8")

    assert code == 1
    assert after != before, "a refusal left ours in place with no markers"
    assert after == ""


def test_an_unwritable_result_says_it_is_still_ours():
    """When even a blank write fails there is nothing left but to be loud.

    A driver cannot make git abort, so the only honest outcome is a message
    naming the file and saying it is not a merge of theirs.
    """
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        base_path, ours_path, theirs_path = (root / "O", root / "A", root / "B")
        base_path.write_text(render(catalog({"a": unit("old")})), encoding="utf-8")
        ours_path.write_text(render(catalog({"a": unit("ours")})), encoding="utf-8")
        theirs_path.write_text(render(catalog({"a": unit("theirs")})), encoding="utf-8")
        ours_path.chmod(0o444)
        try:
            ours_path.write_text("probe", encoding="utf-8")
        except OSError:
            pass
        else:
            ours_path.chmod(0o644)
            ours_path.write_text(render(catalog({"a": unit("ours")})), encoding="utf-8")
            print("ok (skipped: this user can write a read-only file)")
            return
        result = subprocess.run(
            [sys.executable, str(DRIVER), str(base_path), str(ours_path), str(theirs_path), "Localizable.xcstrings"],
            capture_output=True,
            text=True,
        )
        ours_path.chmod(0o644)

    assert result.returncode == 1
    assert "must not be committed" in result.stderr, result.stderr


def test_a_conflict_key_sharing_a_line_keeps_every_side_intact():
    """A compacted catalog must not lose the text around the conflicting key."""
    base = '{"sourceLanguage":"en","strings":{"a":{"v":"BASE"},"b":{"v":"KEEP"}},"version":"1.0"}'
    ours = base.replace("BASE", "OURS")
    theirs = base.replace("BASE", "THEIRS")
    code, merged, _ = run(base, ours, theirs)

    assert code == 1
    # Per-key replacement would have eaten the '{"sourceLanguage":...,"strings":{'
    # prefix, leaving it in neither side of the conflict.
    assert merged.count('"sourceLanguage"') == 3, merged
    assert_conflict_preserves(merged, "OURS", "THEIRS", "BASE", "KEEP")
    assert len(conflict_regions(merged)) == 1, merged


def test_two_conflict_keys_on_one_line_stay_balanced_and_lossless():
    """Overlapping per-key ranges must not clobber one another's text."""
    base = (
        '{\n  "sourceLanguage" : "en",\n  "strings" : {\n'
        '    "a": { "v": "B1" }, "b": { "v": "B2" }\n'
        '  },\n  "version" : "1.0"\n}\n'
    )
    ours = base.replace("B1", "O1").replace("B2", "O2")
    theirs = base.replace("B1", "T1").replace("B2", "T2")
    code, merged, _ = run(base, ours, theirs)

    assert code == 1
    # conflict_regions() asserts the markers balance; an overlapping
    # replacement produced a stray '||||||| base' with no opening marker.
    assert len(conflict_regions(merged)) == 1, merged
    # Ours' value for the second key was truncated to ',: "O2" }'.
    assert '"b": { "v": "O2" }' in merged, merged
    assert_conflict_preserves(merged, "O1", "O2", "T1", "T2", "B1", "B2")


def test_merging_a_reformatted_base_in_takes_the_base_format():
    """A base that only rewrote the catalog's layout keeps its layout through a branch's merge of it (#50146).

    #40447 compacted the agent-pane catalog from 458k lines to 267k and changed no value; merging that base
    into a branch kept the branch's nested text for every key, so the branch's diff put 360k lines back.
    """
    base = catalog({key: unit(key) for key in "abc"})
    pull_request = catalog({key: unit(key) for key in "abpc"})
    newer_base = catalog({key: unit(key) for key in "abcq"})
    compact = json.dumps(newer_base, ensure_ascii=False, separators=(",", ":")) + "\n"
    code, merged, stderr = run(base, render(pull_request), compact)
    assert code == 0, stderr
    expected = catalog({key: unit(key) for key in "abpcq"})
    assert json.loads(merged) == expected
    # Every key base carries is base's text, verbatim; only the branch's own key is the branch's.
    for key in "abcq":
        assert json.dumps(key) + ":" + json.dumps(unit(key), separators=(",", ":")) in merged, merged
    assert len(merged.splitlines()) < len(render(pull_request).splitlines()), merged


def test_our_own_reformat_is_kept():
    """The rule only follows the side that rewrote a key; a branch's own rewrite stays the branch's."""
    base = catalog({key: unit(key) for key in "abc"})
    ours = json.dumps(catalog({key: unit(key) for key in "abc"}), separators=(",", ":")) + "\n"
    theirs = catalog({key: unit(key) for key in "abcq"})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    assert json.loads(merged) == catalog({key: unit(key) for key in "abcq"})
    assert '"a":' + json.dumps(unit("a"), separators=(",", ":")) in merged, merged


def test_escaped_keys_and_lazy_layout_views_preserve_exact_semantics():
    """Escaped JSON keys, cached spans/values, and verbatim fast paths match exact JSON semantics."""
    base = catalog({'k"1': unit("B1"), "same": unit("S"), "keep\\nline": unit("K")})
    ours = catalog({'k"1': unit("B1"), "same": unit("S"), "keep\\nline": unit("K"), "ours_add": unit("O")})
    theirs = catalog({'k"1': unit("T1"), "same": unit("S"), "keep\\nline": unit("K"), "theirs_add": unit("T")})
    code, merged, stderr = run(base, ours, theirs)
    assert code == 0, stderr
    parsed = json.loads(merged)["strings"]
    assert parsed['k"1'] == unit("T1")
    assert parsed["ours_add"] == unit("O")
    assert parsed["theirs_add"] == unit("T")

    driver = load_driver()
    text = render(ours)
    top = driver.Layout(text, text.index("{"))
    strings = driver.Layout(text, top.spans["strings"][1])
    assert set(strings.values) == set(ours["strings"])
    assert json.loads(strings.values['k"1']) == unit("B1")


def main():
    tests = [value for name, value in sorted(globals().items()) if name.startswith("test_")]
    for test in tests:
        test()
        print(f"ok {test.__name__}")
    print(f"\n{len(tests)} tests passed")


if __name__ == "__main__":
    main()
