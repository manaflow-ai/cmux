#!/usr/bin/env python3
"""Tests of scripts/cmux-next/cef-pak-drop.py: which entries leave resources.pak, and that every
other resource and alias reads back the same."""

from __future__ import annotations

import importlib.util
import os
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/cmux-next/cef-pak-drop.py"
spec = importlib.util.spec_from_file_location("cef_pak_drop", SCRIPT)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)

HEADER = """\
#define IDR_ABOUT_UI_CREDITS_CSS 14000
#define IDR_INTRO_SOUND_ALL_SET_FLAC 15500
#define IDR_INTRO_SOUND_LOGO_FLAC 15504
#define IDR_AUDIO_SPATIALIZATION_COMPOSITE 47379
"""


def pak(resources: list[tuple[int, bytes]], aliases: list[tuple[int, int]] = ()) -> bytes:
    """A format 5 pak of (id, data) resources and (alias id, entry index) aliases."""
    offset = 12 + 6 * (len(resources) + 1) + 4 * len(aliases)
    out = struct.pack("<IB3xHH", 5, 1, len(resources), len(aliases))
    for rid, data in resources:
        out += struct.pack("<HI", rid, offset)
        offset += len(data)
    out += struct.pack("<HI", 0, offset)
    for rid, idx in aliases:
        out += struct.pack("<HH", rid, idx)
    return out + b"".join(data for _, data in resources)


def read(data: bytes) -> dict[int, bytes]:
    """Every id (aliases included) to its bytes, as Chromium's DataPack resolves them."""
    _, count, aliases = struct.unpack_from("<IxxxxHH", data, 0)
    entries = [struct.unpack_from("<HI", data, 12 + 6 * i) for i in range(count + 1)]
    out = {entries[i][0]: data[entries[i][1]:entries[i + 1][1]] for i in range(count)}
    at = 12 + 6 * (count + 1)
    for i in range(aliases):
        rid, idx = struct.unpack_from("<HH", data, at + 4 * i)
        out[rid] = data[entries[idx][1]:entries[idx + 1][1]]
    return out


SOURCE = pak(
    [(14000, b"body{}"), (15500, b"fLaC" + b"a" * 40), (15504, b"fLaC" + b"b" * 9), (20000, b"<html>"),
     (47379, b"fLaC" + b"hrtf")],
    [(14001, 0), (15501, 1), (20001, 3)],
)


def test_drops_only_the_named_flac_entries():
    new, dropped = tool.drop(SOURCE, tool.intro_sound_ids(HEADER))
    assert sorted(dropped) == [15500, 15504]
    before, after = read(SOURCE), read(new)
    assert set(after) == {14000, 14001, 20000, 20001, 47379}
    for rid in after:
        assert after[rid] == before[rid], rid
    assert len(SOURCE) - len(new) == 44 + 13 + 2 * 6 + 4


def test_an_id_whose_data_is_not_flac_stays():
    source = pak([(15500, b"not audio"), (20000, b"x")])
    new, dropped = tool.drop(source, {15500: "IDR_INTRO_SOUND_ALL_SET_FLAC"})
    assert dropped == [] and new == source


def test_only_intro_sound_names_are_read():
    assert tool.intro_sound_ids(HEADER) == {15500: "IDR_INTRO_SOUND_ALL_SET_FLAC", 15504: "IDR_INTRO_SOUND_LOGO_FLAC"}


def test_refuses_other_formats_and_bad_offsets():
    for bad in (struct.pack("<I", 4) + SOURCE[4:], SOURCE[:-3]):
        try:
            tool.drop(bad, {15500: "x"})
        except ValueError:
            continue
        raise AssertionError("accepted a pak it cannot rewrite")


def test_cli_rewrites_in_place_and_leaves_it_without_a_header():
    with tempfile.TemporaryDirectory() as tmp:
        path, header = os.path.join(tmp, "resources.pak"), os.path.join(tmp, "cef_pack_resources.h")
        Path(path).write_bytes(SOURCE)
        missing = subprocess.run([sys.executable, "-I", str(SCRIPT), path, header], capture_output=True, text=True)
        assert missing.returncode == 0 and "warning:" in missing.stdout
        assert Path(path).read_bytes() == SOURCE
        Path(header).write_text(HEADER)
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), path, header], capture_output=True, text=True)
        assert done.returncode == 0, done.stderr
        assert "IDR_INTRO_SOUND_ALL_SET_FLAC" in done.stdout
        assert 15500 not in read(Path(path).read_bytes())
        assert not os.path.exists(path + ".tmp")


# --- locale.pak strings ---------------------------------------------------------------------

STRINGS_HEADER = """\
#define IDS_DEFAULT_TAB_TITLE 320
#define IDS_NTP_TITLE 900
#define IDS_NTP_CUSTOMIZE_DEFAULT_LABEL 901
#define IDS_GLIC_WINDOW_TITLE 902
#define IDS_GLIC_SHARED 903
#define IDS_COMPOSE_SUGGESTION_MAIN_TEXT 904
#define IDS_SETTINGS_TITLE 905
"""

LOCALE = pak(
    [(320, b"Untitled"), (900, b"New Tab"), (901, b"Default"), (902, b"Assistant"), (903, b"Shared"),
     (904, b"Help me write"), (905, b"Settings")],
    # 906 is a kept string whose text is the same as 903's, so the pak aliases it.
    [(906, 4)],
)


def test_string_ids_are_the_trimmed_features_less_what_kept_pages_read():
    ids = tool.string_ids(STRINGS_HEADER)
    assert ids == {900: "IDS_NTP_TITLE", 902: "IDS_GLIC_WINDOW_TITLE", 903: "IDS_GLIC_SHARED"}


def test_trimmed_strings_read_empty_and_keep_their_ids():
    new, emptied = tool.empty_strings(LOCALE, tool.string_ids(STRINGS_HEADER))
    # 903 stays: kept id 906 aliases its data.
    assert sorted(emptied) == [900, 902]
    before, after = read(LOCALE), read(new)
    assert set(after) == set(before)
    assert after[900] == b"" and after[902] == b""
    for rid in after:
        if rid not in (900, 902):
            assert after[rid] == before[rid], rid
    assert len(LOCALE) - len(new) == len(b"New Tab") + len(b"Assistant")
    assert tool.empty_strings(new, tool.string_ids(STRINGS_HEADER)) == (new, [])


def test_cli_trims_every_locale_pak_and_leaves_them_without_a_header():
    with tempfile.TemporaryDirectory() as tmp:
        paks = [os.path.join(tmp, f"{lang}.pak") for lang in ("en", "fr")]
        for path in paks:
            Path(path).write_bytes(LOCALE)
        header = os.path.join(tmp, "cef_pack_strings.h")
        missing = subprocess.run([sys.executable, "-I", str(SCRIPT), "--strings", header, *paks],
                                 capture_output=True, text=True)
        assert missing.returncode == 0 and "warning:" in missing.stdout
        assert all(Path(path).read_bytes() == LOCALE for path in paks)
        Path(header).write_text(STRINGS_HEADER)
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), "--strings", header, *paks, paks[0] + ".gone"],
                              capture_output=True, text=True)
        assert done.returncode == 0, done.stderr
        assert "warning:" in done.stdout  # the missing pak
        for path in paks:
            assert read(Path(path).read_bytes())[900] == b""
            assert not os.path.exists(path + ".tmp")


# --- WebUI resource maps ----------------------------------------------------------------------

def macho(strings: list[str], maps: list[list[tuple[str, int]]], stride: int = 32) -> bytes:
    """A 64-bit Mach-O with a __TEXT,__cstring of strings and a __DATA_CONST,__const of maps:
    entries of (chained-fixup rebase to the path, id), one map after another."""
    header_size = 32 + 72 + 80 + 72 + 80
    cstring = b"".join(s.encode() + b"\0" for s in strings)
    at = {s: header_size + cstring.index(s.encode() + b"\0") for s in strings}
    data = bytearray()
    for run in maps:
        for path, rid in run:
            entry = struct.pack("<QiI", (1 << 62) | at[path], rid, 0)
            data += entry + b"\0" * (stride - len(entry))
        data += b"\0" * stride  # a gap between maps
    data_at = header_size + len(cstring)
    out = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, 2, 72 * 2 + 80 * 2, 0, 0)
    for segment, section, offset, body in (("__TEXT", "__cstring", header_size, cstring),
                                           ("__DATA_CONST", "__const", data_at, data)):
        out += struct.pack("<II16sQQQQiiII", 0x19, 152, segment.encode(), offset, len(body), offset,
                           len(body), 3, 3, 1, 0)
        out += struct.pack("<16s16sQQIIIIIIII", section.encode(), segment.encode(), offset, len(body),
                           offset, 0, 0, 0, 0, 0, 0, 0)
    assert len(out) == header_size
    return out + cstring + bytes(data)


PAGES = [("new_tab_page.html", 20540), ("new_tab_page.js", 20541), ("shared.rollup.js", 20542)]
SETTINGS = [("settings.html", 22276), ("settings.js", 22277), ("shared.rollup.js", 22278)]
# A map whose top-level pages are a dropped group plus another page: not that group.
MIXED = [("history.html", 20060), ("history.js", 20061), ("other.html", 20062)]
# Another map also serves 20541, so it stays.
SHARED = [("new_tab_page.js", 20541)]
MAPS = [PAGES, SETTINGS, MIXED, SHARED]
BINARY = macho(sorted({p for run in MAPS for p, _ in run}), MAPS)
IDS = {rid for run in MAPS for _, rid in run} | {15500}


def test_resource_maps_read_back_each_map():
    for stride in (16, 32):
        maps = tool.resource_maps(macho(sorted({p for run in MAPS for p, _ in run}), MAPS, stride), IDS)
        assert maps == MAPS, maps


def test_a_page_group_goes_and_what_others_list_or_the_header_names_stays():
    pages, found = tool.webui_ids(tool.resource_maps(BINARY, IDS), {20542: "IDR_NAMED"})
    assert found == ["New Tab page"]
    assert pages == {20540: "New Tab page"}


def test_universal_binary_reads_its_arm64_slice():
    fat = struct.pack(">II", 0xCAFEBABE, 2)
    first = 8 + 20 * 2
    fat += struct.pack(">iiIII", 0x01000007, 3, first, 4, 2)
    fat += struct.pack(">iiIII", 0x0100000C, 0, first + 4, len(BINARY), 2)
    assert tool.macho_slice(fat + b"x86!" + BINARY) == BINARY
    for bad in (b"\0" * 64, struct.pack(">II", 0xCAFEBABE, 0)):
        try:
            tool.macho_slice(bad)
        except ValueError:
            continue
        raise AssertionError("accepted a binary it cannot read")


def test_cli_drops_pages_and_sounds_and_leaves_pages_without_maps():
    source = pak([(15500, b"fLaC" + b"s" * 30)] + [(rid, b"<%d>" % rid) for run in MAPS for _, rid in run
                                                    if rid != 20541] + [(20541, b"ntp.js")])
    source = pak(sorted(read(source).items()))
    with tempfile.TemporaryDirectory() as tmp:
        path, header, binary = (os.path.join(tmp, n) for n in ("resources.pak", "cef_pack_resources.h", "CEF"))
        Path(header).write_text(HEADER)
        Path(binary).write_bytes(b"not a binary")
        Path(path).write_bytes(source)
        args = [sys.executable, "-I", str(SCRIPT), path, header, "--webui", binary]
        done = subprocess.run(args, capture_output=True, text=True)
        assert done.returncode == 0 and "warning:" in done.stdout, done
        assert set(read(Path(path).read_bytes())) == set(read(source)) - {15500}
        Path(binary).write_bytes(BINARY)
        Path(path).write_bytes(source)
        done = subprocess.run(args, capture_output=True, text=True)
        assert done.returncode == 0, done.stderr
        assert "New Tab page" in done.stdout
        after = read(Path(path).read_bytes())
        assert set(after) == set(read(source)) - {15500, 20540, 20542}
        assert all(after[rid] == data for rid, data in read(source).items() if rid in after)


PNG = b"\x89PNG\r\n\x1a\n" + b"\0\0\0\rIHDR" + b"p" * 20
# The omnibox popup's map lists images/create_images.png (id 20900), which Chromium's
# native code also loads as a bitmap at startup: dropping it LOG(FATAL)s "Unable to
# load bitmap image with id 20900" (cef-157.0.0-cmux.48, PR 42293).
BITMAP_MAP = [("omnibox_popup.html", 20901), ("omnibox_popup_aim.html", 20902),
              ("omnibox_popup_full.html", 20903), ("images/create_images.png", 20904),
              ("images/gz.png", 20905), ("animations/native.json", 20906), ("popup.js", 20907)]


def test_bitmaps_and_native_lottie_of_a_dropped_page_stay():
    import gzip
    binary = macho(sorted(p for p, _ in BITMAP_MAP), [BITMAP_MAP])
    data = {20901: b"<html>", 20902: b"<html2>", 20903: b"<html3>", 20904: PNG,
            20905: gzip.compress(PNG), 20906: b"LOTTIE" + b"{}" * 8, 20907: b"js()"}
    source = pak(sorted(data.items()))
    with tempfile.TemporaryDirectory() as tmp:
        path, header, fw = (os.path.join(tmp, n) for n in ("resources.pak", "cef_pack_resources.h", "CEF"))
        Path(header).write_text(HEADER)
        Path(fw).write_bytes(binary)
        Path(path).write_bytes(source)
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), path, header, "--webui", fw],
                              capture_output=True, text=True)
        assert done.returncode == 0, done
        assert "omnibox popup" in done.stdout, done.stdout
        after = read(Path(path).read_bytes())
        assert set(after) == {20904, 20905, 20906}, sorted(after)
        assert all(after[rid] == data[rid] for rid in after)


def test_the_build_guard_names_a_lost_image():
    before = pak([(1, PNG), (2, b"js()"), (3, b"\x1e\x9b" + b"br" * 4)], [(4, 0)])
    after = pak([(2, b"js()")])
    assert tool.lost_images(before, after) == [1, 3, 4]
    assert tool.lost_images(before, before) == []


def test_an_alias_a_kept_page_lists_keeps_the_entry_it_points_to():
    # grit dedupes equal files: Settings' shared.js (30011) can be an alias of the New Tab
    # page's entry (30002). Dropping that entry must not take the kept page's id with it.
    dropped_map = [("new_tab_page.html", 30001), ("ntp_shared.js", 30002)]
    kept_map = [("settings.html", 30010), ("shared.js", 30011)]
    binary = macho(sorted(p for run in (dropped_map, kept_map) for p, _ in run), [dropped_map, kept_map])
    source = pak([(30001, b"<ntp>"), (30002, b"shared()"), (30010, b"<settings>")], [(30011, 1)])
    with tempfile.TemporaryDirectory() as tmp:
        path, header, fw = (os.path.join(tmp, n) for n in ("resources.pak", "cef_pack_resources.h", "CEF"))
        Path(header).write_text(HEADER)
        Path(fw).write_bytes(binary)
        Path(path).write_bytes(source)
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), path, header, "--webui", fw],
                              capture_output=True, text=True)
        assert done.returncode == 0, done
        after = read(Path(path).read_bytes())
        assert 30001 not in after, sorted(after)
        assert after.get(30011) == b"shared()" and after[30010] == b"<settings>", after


def test_nested_webui_groups_match_full_html_set_and_keep_unmatched_nested_maps():
    # Nested .html maps (reading mode side panel, New Tab page extension) match their full
    # .html path set; top-level groups (Chrome feedback) still match top-level HTML even when
    # nested helper HTMLs are present; unrelated nested maps (pdf/index.html) stay untouched.
    read_anything = [("images/empty_state.svg", 40001), ("app/read_anything.html", 40002), ("read_anything.js", 40003)]
    ntp_ext = [("new_tab_page_extension/new_tab_page.html", 40010), ("new_tab_page_extension/new_tab_page.js", 40011)]
    feedback = [("feedback.html", 40020), ("report_unsafe_site.html", 40021),
                ("html/system_info.html", 40022), ("feedback.js", 40023)]
    pdf = [("pdf/index.html", 40030), ("pdf/main.js", 40031)]
    mixed_nested = [("app/read_anything.html", 40040), ("app/extra.html", 40041)]
    maps = [read_anything, ntp_ext, feedback, pdf, mixed_nested]
    binary = macho(sorted({p for run in maps for p, _ in run}), maps)
    ids = {rid for run in maps for _, rid in run}
    pages, found = tool.webui_ids(tool.resource_maps(binary, ids), {})
    assert sorted(found) == ["Chrome feedback", "New Tab page extension", "reading mode side panel"], found
    assert set(pages) == {40001, 40002, 40003, 40010, 40011, 40020, 40021, 40022, 40023}, sorted(pages)
    assert 40030 not in pages and 40031 not in pages
    assert 40040 not in pages and 40041 not in pages


def test_webui_path_prefixes_drop_dead_components_while_keeping_shared_and_kept_entries():
    # A shared chrome://resources map holds both kept components (color_change_listener) and
    # dead Chrome-only components (composebox, searchbox). GRIT's parallel IDR_* macro table
    # must not block dropping dead component entries, while a kept WebUI entry sharing an id
    # (or a header-named id) must still preserve it.
    resources_map = [
        ("cr_components/color_change_listener/colors.js", 50001),
        ("cr_components/composebox/composebox.js", 50002),
        ("cr_components/searchbox/searchbox.js", 50003),
        ("cr_components/most_visited/most_visited.js", 50004),
        ("cr_components/search/audio_wave.js", 50005),
    ]
    macro_map = [
        ("IDR_CR_COMPONENTS_COLOR_CHANGE_LISTENER_COLORS_JS", 50001),
        ("IDR_CR_COMPONENTS_COMPOSEBOX_COMPOSEBOX_JS", 50002),
        ("IDR_CR_COMPONENTS_SEARCHBOX_SEARCHBOX_JS", 50003),
        ("IDR_CR_COMPONENTS_MOST_VISITED_MOST_VISITED_JS", 50004),
        ("IDR_CR_COMPONENTS_SEARCH_AUDIO_WAVE_JS", 50005),
    ]
    kept_page = [("settings.html", 50010), ("reused.js", 50004)]
    maps = [resources_map, macro_map, kept_page]
    binary = macho(sorted({p for run in maps for p, _ in run}), maps)
    ids = {rid for run in maps for _, rid in run}
    pages, found = tool.webui_ids(tool.resource_maps(binary, ids), {50005: "IDR_NAMED_SEARCH"})
    assert 50001 not in pages, pages  # kept component
    assert 50002 in pages and pages[50002] == "AI composebox component"
    assert 50003 in pages and pages[50003] == "New Tab searchbox component"
    assert 50004 not in pages, pages  # shared with kept settings.html map
    assert 50005 not in pages, pages  # named in cef_pack_resources.h
    assert "AI composebox component" in found and "New Tab searchbox component" in found


def macho_with_named_table(strings, maps, named_rows):
    """Minimal 64-bit Mach-O with both {ptr, id} WebUI maps and {id, pad, ptr} GRIT name rows."""
    blob, offsets = b"", {}
    for s in strings:
        offsets[s] = len(blob)
        blob += s.encode() + b"\0"
    const = bytearray()
    for run in maps:
        for path, rid in run:
            const += struct.pack("<QiI", (1 << 40) | (0x1000 + offsets[path]), rid, 0)
        const += b"\0" * 40
    for rid, name in named_rows:
        const += struct.pack("<IIQ", rid, 0, (1 << 40) | (0x1000 + offsets[name]))
    header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, 1, 72 + 2 * 80, 0, 0)
    cmd = struct.pack("<II16sQQQQIIII", 0x19, 72 + 2 * 80, b"__DATA_CONST", 0, 0, 0, 0, 0, 0, 2, 0)
    s1 = struct.pack("<16s16sQQIIIIIIII", b"__cstring", b"__DATA_CONST", 0x1000, len(blob), 0x1000, 0, 0, 0, 0, 0, 0, 0)
    s2 = struct.pack("<16s16sQQIIIIIIII", b"__const", b"__DATA_CONST", 0x8000, len(const), 0x8000, 0, 0, 0, 0, 0, 0, 0)
    out = bytearray(0x8000 + len(const))
    out[:len(header) + len(cmd) + len(s1) + len(s2)] = header + cmd + s1 + s2
    out[0x1000:0x1000 + len(blob)] = blob
    out[0x8000:0x8000 + len(const)] = const
    return bytes(out)


def test_drops_tracing_named_resources_and_chrome_internal_webui_pages():
    # Verifies header/binary-named chrome://tracing resources (IDR_TRACING_ABOUT_TRACING_{HTML,JS}),
    # dead Chrome internal WebUI maps (traces_internals, omnibox, bluetooth_internals, web_app_settings),
    # and cr_components/app_management/ are dropped while preserving kept pages, native images,
    # and unrelated binary-named entries (chrome_track_event_extension_descriptor).
    traces = [("traces_internals.html", 60001), ("traces.js", 60002)]
    omnibox = [("aim_eligibility.html", 60010), ("logs.html", 60011), ("ml/ml.html", 60012), ("omnibox.html", 60013)]
    app_settings = [("web_app_settings.html", 60020), ("app.js", 60021)]
    shared_res = [
        ("cr_components/app_management/app_management.mojom-webui.js", 60030),
        ("cr_components/color_change_listener/colors.js", 60031),
    ]
    kept_discards = [("discards.html", 60040), ("discards.js", 60041)]
    named_rows = [
        (60050, "chrome_track_event_extension_descriptor"),
        (60051, "IDR_TRACING_ABOUT_TRACING_HTML"),
        (60052, "IDR_TRACING_ABOUT_TRACING_JS"),
    ]
    maps = [traces, omnibox, app_settings, shared_res, kept_discards]
    strings = sorted({p for run in maps for p, _ in run} | {n for _, n in named_rows})
    fw = macho_with_named_table(strings, maps, named_rows)
    source = pak([
        (60001, b"<traces>"), (60002, b"traces()"),
        (60010, b"<aim>"), (60011, b"<logs>"), (60012, b"<ml>"), (60013, b"<omnibox>"),
        (60020, b"<app-settings>"), (60021, b"app()"),
        (60030, b"appMgmt()"), (60031, b"colors()"),
        (60040, b"<discards>"), (60041, b"discards()"),
        (60050, b"proto-descriptor"),
        (60051, b"<html>about_tracing</html>"),
        (60052, b"// about_tracing.js"),
    ])
    with tempfile.TemporaryDirectory() as tmp:
        path, header, bin_path = (os.path.join(tmp, n) for n in ("resources.pak", "cef_pack_resources.h", "CEF"))
        Path(header).write_text(HEADER + "#define IDR_TRACING_ABOUT_TRACING_HTML 60051\n")
        Path(bin_path).write_bytes(fw)
        Path(path).write_bytes(source)
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), path, header, "--webui", bin_path],
                              capture_output=True, text=True)
        assert done.returncode == 0, done
        after = read(Path(path).read_bytes())
        for dropped_id in (60001, 60002, 60010, 60011, 60012, 60013, 60020, 60021, 60030, 60051, 60052):
            assert dropped_id not in after, (dropped_id, sorted(after))
        for kept_id in (60031, 60040, 60041, 60050):
            assert kept_id in after, (kept_id, sorted(after))



def test_keeps_web_distiller_and_shopping_while_dropping_histograms_and_chrome_only_webui_pages():
    # Verifies histograms and Chrome-only WebUI maps (whats_new, app_home, data_sharing, etc.)
    # and cr_components/page_image_service/ are dropped, while keeping IDR_WEB_DISTILLER_*
    # (Chromium 159's ReadAnythingOmniboxController CHECK-crashes with SIGTRAP when
    # IDR_WEB_DISTILLER_TRIGGERING_JS is missing), IDR_QUERY_SHOPPING_META_JS, batch_upload,
    # help_bubble, d3, and IDR_LONG_PAGE_SERIALIZED_MODEL.
    whats_new = [("whats_new.html", 61001), ("whats_new.js", 61002)]
    app_home = [("app_home.html", 61010), ("app_home.js", 61011)]
    data_sharing = [("data_sharing.html", 61020), ("data_sharing_api.html", 61021), ("api.js", 61022)]
    shared_res = [
        ("cr_components/page_image_service/browser_proxy.js", 61030),
        ("cr_components/help_bubble/help_bubble.css.js", 61031),
        ("d3/d3.min.js", 61032),
    ]
    kept_batch = [("batch_upload.html", 61040), ("batch_upload.js", 61041)]
    named_rows = [
        (61050, "IDR_QUERY_SHOPPING_META_JS"),
        (61051, "IDR_WEB_DISTILLER_VIEWER_HTML"),
        (61052, "IDR_HISTOGRAMS_HISTOGRAMS_INTERNALS_JS"),
        (61053, "IDR_LONG_PAGE_SERIALIZED_MODEL"),
        (61054, "IDR_WEB_DISTILLER_VIEWER_JS"),
        (61055, "IDR_WEB_DISTILLER_JS"),
        (61056, "IDR_WEB_DISTILLER_TRIGGERING_JS"),
    ]
    maps = [whats_new, app_home, data_sharing, shared_res, kept_batch]
    strings = sorted({p for run in maps for p, _ in run} | {n for _, n in named_rows})
    fw = macho_with_named_table(strings, maps, named_rows)
    source = pak([
        (61001, b"<whats-new>"), (61002, b"whatsNew()"),
        (61010, b"<apps>"), (61011, b"apps()"),
        (61020, b"<ds>"), (61021, b"<ds-api>"), (61022, b"ds()"),
        (61030, b"imgSvc()"), (61031, b"helpBubble()"), (61032, b"d3()"),
        (61040, b"<batch>"), (61041, b"batch()"),
        (61050, b"shoppingMeta()"), (61051, b"<html>distiller</html>"),
        (61052, b"histograms()"), (61053, b"model-bytes"),
        (61054, b"viewerJs()"), (61055, b"distillerJs()"),
        (61056, b"$$MIN_SCORE_PLACEHOLDER $$MIN_CONTENT_LENGTH_PLACEHOLDER"),
    ])
    with tempfile.TemporaryDirectory() as tmp:
        path, header, bin_path = (os.path.join(tmp, n) for n in ("resources.pak", "cef_pack_resources.h", "CEF"))
        Path(header).write_text(HEADER)
        Path(bin_path).write_bytes(fw)
        Path(path).write_bytes(source)
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), path, header, "--webui", bin_path],
                              capture_output=True, text=True)
        assert done.returncode == 0, done
        after = read(Path(path).read_bytes())
        for dropped_id in (61001, 61002, 61010, 61011, 61020, 61021, 61022, 61030, 61052):
            assert dropped_id not in after, (dropped_id, sorted(after))
        for kept_id in (61031, 61032, 61040, 61041, 61050, 61051, 61053, 61054, 61055, 61056):
            assert kept_id in after, (kept_id, sorted(after))


def test_drops_dead_index_html_webui_maps_small_pages_history_component_and_extra_strings():
    # Verifies WEBUI_INDEX_PAGES drops Chrome-only index.html maps matched by unique marker
    # (sync_internals, access_code_cast) while keeping unrelated index.html maps (net-internals),
    # drops cr_components/history/ and small Chrome-only pages (gcm_internals, profile_internals),
    # and empties new Chrome-only STRING_PREFIXES in --strings mode.
    sync_int = [("index.html", 62001), ("sync_node_browser.css", 62002), ("about.js", 62003)]
    net_int = [("index.html", 62010), ("dns_view.js", 62011), ("main.js", 62012)]
    gcm_int = [("gcm_internals.html", 62020), ("gcm.js", 62021)]
    shared_res = [
        ("cr_components/history/history.mojom-webui.js", 62030),
        ("cr_components/localized_link/localized_link.js", 62031),
    ]
    maps = [sync_int, net_int, gcm_int, shared_res]
    strings = sorted({p for run in maps for p, _ in run})
    fw = macho_with_named_table(strings, maps, [])
    source = pak([
        (62001, b"<sync>"), (62002, b".sync{}"), (62003, b"sync()"),
        (62010, b"<net>"), (62011, b"dns()"), (62012, b"net()"),
        (62020, b"<gcm>"), (62021, b"gcm()"),
        (62030, b"hist()"), (62031, b"link()"),
    ])
    with tempfile.TemporaryDirectory() as tmp:
        path, header, bin_path = (os.path.join(tmp, n) for n in ("resources.pak", "cef_pack_resources.h", "CEF"))
        Path(header).write_text(HEADER)
        Path(bin_path).write_bytes(fw)
        Path(path).write_bytes(source)
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), path, header, "--webui", bin_path],
                              capture_output=True, text=True)
        assert done.returncode == 0, done
        after = read(Path(path).read_bytes())
        for dropped_id in (62001, 62002, 62003, 62020, 62021, 62030):
            assert dropped_id not in after, (dropped_id, sorted(after))
        for kept_id in (62010, 62011, 62012, 62031):
            assert kept_id in after, (kept_id, sorted(after))

        # Verify new Chrome-only STRING_PREFIXES in --strings mode.
        str_hdr = os.path.join(tmp, "cef_pack_strings.h")
        lpak_path = os.path.join(tmp, "locale.pak")
        Path(str_hdr).write_text(
            "#define IDS_MEDIA_ROUTER_CAST_BUTTON 63001\n"
            "#define IDS_UPDATER_STATUS_TEXT 63002\n"
            "#define IDS_ASH_SHELF_TOOLTIP 63003\n"
            "#define IDS_SETTINGS_PRIVACY_TITLE 63004\n"
        )
        Path(lpak_path).write_bytes(pak([
            (63001, b"Cast"), (63002, b"Checking for updates"),
            (63003, b"Shelf"), (63004, b"Privacy and security"),
        ]))
        done_s = subprocess.run([sys.executable, "-I", str(SCRIPT), "--strings", str_hdr, lpak_path],
                                capture_output=True, text=True)
        assert done_s.returncode == 0, done_s
        after_s = read(Path(lpak_path).read_bytes())
        assert after_s[63001] == b"" and after_s[63002] == b"" and after_s[63003] == b""
        assert after_s[63004] == b"Privacy and security"


def test_keep_native_resources_blocks_known_check_fail_resources():
    # Chromium C++ LoadDataResourceString + CHECK resources that must stay protected.
    protected_samples = (
        "IDR_WEB_DISTILLER_TRIGGERING_JS",
        "IDR_WEB_DISTILLER_VIEWER_HTML",
        "IDR_WEB_DISTILLER_VIEWER_JS",
        "IDR_WEB_DISTILLER_JS",
        "IDR_DISTILLER_IOS_JS",
        "IDR_DOM_DISTILLER_VIEWER_JS",
        "IDR_QUERY_SHOPPING_META_JS",
        "IDR_EXTRACT_PAGE_FEATURES_JS",
        "IDR_LONG_PAGE_SERIALIZED_MODEL",
        "IDR_PHISHING_SERIALIZED_MODEL",
        "IDR_SECURITY_INTERSTITIAL_HTML",
        "IDR_NET_ERROR_HTML",
        "IDR_PDF_VIEWER_HTML",
        "IDR_PRINT_PREVIEW_HTML",
    )
    for name in protected_samples:
        assert tool.is_protected_native_resource(name), f"{name} must match KEEP_NATIVE_RESOURCES"

    # Synthetic overlap detection must flag any attempt to drop protected native resources.
    synthetic_bad = (
        "IDR_TRACING_ABOUT_TRACING_HTML",
        "IDR_WEB_DISTILLER_TRIGGERING_JS",
        "IDR_QUERY_SHOPPING_META_JS",
        "IDR_EXTRACT_PAGE_FEATURES_JS",
        "IDR_LONG_PAGE_SERIALIZED_MODEL",
    )
    violations = tool.validate_drop_config(named_drops=synthetic_bad)
    flagged = {name for name, _ in violations}
    assert flagged == {
        "IDR_WEB_DISTILLER_TRIGGERING_JS",
        "IDR_QUERY_SHOPPING_META_JS",
        "IDR_EXTRACT_PAGE_FEATURES_JS",
        "IDR_LONG_PAGE_SERIALIZED_MODEL",
    }, violations


def test_named_resource_drops_never_overlap_keep_native_resources():
    # Static ratchet: no entry in NAMED_RESOURCE_DROPS may match KEEP_NATIVE_RESOURCES.
    violations = tool.validate_drop_config()
    assert violations == [], f"NAMED_RESOURCE_DROPS overlaps KEEP_NATIVE_RESOURCES: {violations}"
    for name in tool.NAMED_RESOURCE_DROPS:
        assert not tool.is_protected_native_resource(name), name


def test_named_resource_drops_have_smoke_coverage_registry():
    # Static ratchet: every entry in NAMED_RESOURCE_DROPS must be registered in
    # NAMED_RESOURCE_DROP_SMOKE_COVERAGE with a valid case in scripts/cmux-next/cef-pak-smoke.py.
    smoke_script = ROOT / "scripts/cmux-next/cef-pak-smoke.py"
    assert smoke_script.is_file(), f"missing {smoke_script}"
    smoke_spec = importlib.util.spec_from_file_location("cef_pak_smoke_ratchet", smoke_script)
    smoke_mod = importlib.util.module_from_spec(smoke_spec)
    smoke_spec.loader.exec_module(smoke_mod)

    drops = set(tool.NAMED_RESOURCE_DROPS)
    registry = dict(tool.NAMED_RESOURCE_DROP_SMOKE_COVERAGE)
    assert set(registry) == drops, (
        f"NAMED_RESOURCE_DROP_SMOKE_COVERAGE keys {sorted(registry)} must exactly match "
        f"NAMED_RESOURCE_DROPS {sorted(drops)}"
    )
    for drop_name, smoke_case in registry.items():
        assert smoke_case in smoke_mod.SMOKE_CASE_NAMES, (
            f"{drop_name} references unknown smoke case {smoke_case!r}; "
            f"known cases: {sorted(smoke_mod.SMOKE_CASE_NAMES)}"
        )


def test_trim_resources_protects_keep_native_resources_from_webui_maps_and_aliases():
    # Even if a dropped WebUI resource map or alias collides with a KEEP_NATIVE_RESOURCES id
    # (from header or binary GRIT name table), trim_resources must keep it intact.
    dropped_page = [
        ("whats_new.html", 64001),
        ("whats_new.js", 64002),
        ("distiller_trigger.js", 64003),  # id 64003 is IDR_WEB_DISTILLER_TRIGGERING_JS in binary table
        ("shopping_meta.js", 64004),      # id 64004 is IDR_QUERY_SHOPPING_META_JS in header
        ("page_features.js", 64005),      # id 64005 is IDR_EXTRACT_PAGE_FEATURES_JS in binary table
        ("long_model.bin", 64006),        # id 64006 is IDR_LONG_PAGE_SERIALIZED_MODEL in binary table
    ]
    named_rows = [
        (64003, "IDR_WEB_DISTILLER_TRIGGERING_JS"),
        (64005, "IDR_EXTRACT_PAGE_FEATURES_JS"),
        (64006, "IDR_LONG_PAGE_SERIALIZED_MODEL"),
        (64010, "IDR_TRACING_ABOUT_TRACING_HTML"),
    ]
    maps = [dropped_page]
    strings = sorted({p for run in maps for p, _ in run} | {n for _, n in named_rows})
    fw = macho_with_named_table(strings, maps, named_rows)
    # Alias 64099 points to entry index 1 (64002); keep an alias 64098 pointing to 64006 as well.
    source = pak(
        [
            (64001, b"<html>whats-new</html>"),
            (64002, b"whatsNew()"),
            (64003, b"triggerDistiller()"),
            (64004, b"queryShoppingMeta()"),
            (64005, b"extractPageFeatures()"),
            (64006, b"serialized-model-bytes"),
            (64010, b"<html>tracing</html>"),
        ],
        aliases=[(64098, 5)],
    )
    ext_header = HEADER + "#define IDR_QUERY_SHOPPING_META_JS 64004\n"
    with tempfile.TemporaryDirectory() as tmp:
        pak_path = os.path.join(tmp, "resources.pak")
        hdr_path = os.path.join(tmp, "cef_pack_resources.h")
        bin_path = os.path.join(tmp, "CEF")
        Path(pak_path).write_bytes(source)
        Path(hdr_path).write_text(ext_header)
        Path(bin_path).write_bytes(fw)
        done = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), pak_path, hdr_path, "--webui", bin_path],
            capture_output=True, text=True,
        )
        assert done.returncode == 0, done.stderr
        after = read(Path(pak_path).read_bytes())
        for dropped_id in (64001, 64002, 64010):
            assert dropped_id not in after, (dropped_id, sorted(after))
        for kept_id in (64003, 64004, 64005, 64006, 64098):
            assert kept_id in after, (kept_id, sorted(after))

if __name__ == "__main__":
    tests = [value for name, value in sorted(globals().items()) if name.startswith("test_")]
    for test in tests:
        test()
    print(f"cef-pak-drop tests: {len(tests)} ok")
