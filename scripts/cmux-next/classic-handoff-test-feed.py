#!/usr/bin/env python3
"""Make the classic -> cmux-next handoff TEST appcast from a release.yml dry-run appcast.

  classic-handoff-test-feed.py --appcast DRYRUN/appcast.xml --dmg-url URL --out appcast.xml [--title T]

release.yml's dry run (workflow_dispatch on a non-tag ref) signs the DMG with the stable
Sparkle key and writes appcast.xml next to it, with an enclosure URL under a release tag
that does not exist. This keeps that item's EdDSA signature, length, versions and
minimumSystemVersion and points the enclosure at the test copy of the same DMG. The
signature covers the archive bytes, not the URL, so the item stays valid.

Refuses to write a feed that classic would not take or that looks like production:
  - exactly one item, with sparkle:edSignature and a numeric sparkle:version
  - no sparkle:channel (classic stable allows no channels, so it would skip the item)
  - no sparkle:deltas (release.yml builds deltas against unmodified stable DMGs with production URLs;
    a test install re-signed ad hoc by classic-handoff-rc.sh cannot apply them anyway)
  - the DMG URL and release-notes URL are https and outside the production feeds, and no production
    URL appears anywhere in the written appcast
"""
import argparse, re, sys
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)
ET.register_namespace("dc", "http://purl.org/dc/elements/1.1/")
PRODUCTION = (
    "github.com/manaflow-ai/cmux/releases/",
    "files.cmux.com/stable/",
    "files.cmux.com/nightly/",
    "files.cmux.com/rc/",
    "files-next.cmux.com/",
)


def _check_test_url(url: str, label: str) -> None:
    if not url.startswith("https://") or any(p in url for p in PRODUCTION):
        sys.exit(f"refusing {label} {url}: must be https and outside the production feeds")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--appcast", required=True)
    ap.add_argument("--dmg-url", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--title", default="cmux-next release candidate (TEST FEED)")
    ap.add_argument("--release-notes-url", help="test release page URL for sparkle:fullReleaseNotesLink")
    a = ap.parse_args(argv)
    _check_test_url(a.dmg_url, "DMG URL")
    if a.release_notes_url:
        _check_test_url(a.release_notes_url, "release notes URL")
    tree = ET.parse(a.appcast)
    channel = tree.getroot().find("channel")
    items = channel.findall("item")
    if len(items) < 1:
        sys.exit("no <item> in the dry-run appcast")
    # The dry run may also carry a pinned legacy item (scripts/cmux-next/legacy-appcast-item.xml);
    # the RC is the item whose enclosure is this run's cmux-macos.dmg.
    ours = [i for i in items if (i.find("enclosure") is not None and i.find("enclosure").get("url", "").endswith("/cmux-macos.dmg"))]
    if len(ours) != 1:
        sys.exit(f"expected one cmux-macos.dmg item, found {len(ours)}")
    item = ours[0]
    for extra in [i for i in items if i is not item]:
        channel.remove(extra)
    if item.find(f"{{{SPARKLE}}}channel") is not None:
        sys.exit("the item has a sparkle:channel; classic stable would skip it")
    # release.yml builds Sparkle deltas against classic stable releases under the production repo's URL
    # prefix; strip them so the test feed carries full-DMG updates only and never points at production.
    for deltas in list(item.findall(f"{{{SPARKLE}}}deltas")):
        item.remove(deltas)
    notes_tag = f"{{{SPARKLE}}}fullReleaseNotesLink"
    notes_el = item.find(notes_tag)
    if a.release_notes_url:
        if notes_el is None:
            notes_el = ET.SubElement(item, notes_tag)
        notes_el.text = a.release_notes_url
    elif notes_el is not None and any(p in (notes_el.text or "") for p in PRODUCTION):
        item.remove(notes_el)
    version = item.findtext(f"{{{SPARKLE}}}version") or ""
    enclosure = item.find("enclosure")
    if enclosure is None:
        sys.exit("the item has no enclosure")
    version = version or enclosure.get(f"{{{SPARKLE}}}version", "")
    if not re.fullmatch(r"\d+", version):
        sys.exit(f"sparkle:version is not a build number: {version!r}")
    if not enclosure.get(f"{{{SPARKLE}}}edSignature"):
        sys.exit("the enclosure has no sparkle:edSignature")
    enclosure.set("url", a.dmg_url)
    title = item.find("title")
    if title is not None:
        title.text = a.title
    channel.find("title").text = a.title
    rendered = ET.tostring(tree.getroot(), encoding="unicode")
    for forbidden in PRODUCTION:
        if forbidden in rendered:
            sys.exit(f"refusing output: test appcast still references production URL {forbidden!r}")
    tree.write(a.out, xml_declaration=True, encoding="utf-8")
    print(f"wrote {a.out}: build {version}, {enclosure.get('length')} bytes, {a.dmg_url}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
