#!/usr/bin/env python3
"""The sidebar drag matrix: every kind of row that can be dragged x every place a row can be aimed at, with the
wanted result of each cell.

One model of the sidebar's drop rules, independent of the reducer: it computes, per cell, whether the drop is
taken where it is aimed, sent to another place, or refused, and the order of every container afterwards. It
writes the cells `tests/sidebar_dnd_matrix.rs` reads and, with `--grid`, the same cells as a Markdown table.

    python3 sidebar_dnd_matrix_model.py --json sidebar_dnd_matrix.json [--grid OUT.md]

The rules, in short. A row is a band row (the top level of the pinned band), a pinned member (pinned inside a
group) or an unpinned row (everything else, a plain member of a pinned group too). A drag keeps a row's pin.
Pinned rows rest at the band's top level and among the pinned members at the top of any group; unpinned rows at
the list's top level and in any group under its pinned members. Pinned and unpinned rows in one drag are refused
everywhere. A group rests at the top level of its own tier, never inside a group. A place that does not take the
row sends it to the place on the same line that does, else to the nearest one within two rows, else refuses it.
"""
import argparse, copy, json

# ---------------------------------------------------------------- fixtures (made-up names)
def fx(band, lst, groups):
    return {"band": band, "list": lst, "groups": groups}

def G(members, pinned=(), folded=False):
    return {"members": list(members), "pinned": list(pinned), "folded": folded}

GROUPS = {
    "PGA": G(["a1", "a2", "a3", "a4"], ["a1", "a2"]),      # pinned group, open, two members pinned inside it
    "PGF": G(["f1", "f2"], folded=True),                   # pinned group, folded
    "PGE": G([]),                                          # pinned group, open, empty
    "GA": G(["b1", "b2", "b3", "b4"], ["b1", "b2"]),       # group, open, two members pinned inside it
    "GF": G(["h1", "h2"], folded=True),                    # group, folded
    "GE": G([]),                                           # group, open, empty
}
FIXTURES = {
    "base": fx(["p1", "PGA", "p2", "PGF", "PGE", "p3"], ["w1", "GA", "w2", "GF", "GE", "w3", "w4"], GROUPS),
    "ends-open": fx(["p1", "p2", "PGF", "PGE", "p3", "PGA"], ["w1", "w2", "GF", "GE", "w3", "w4", "GA"], GROUPS),
    "ends-folded": fx(["p1", "PGA", "p2", "PGE", "p3", "PGF"], ["w1", "GA", "w2", "GE", "w3", "w4", "GF"], GROUPS),
    "ends-empty": fx(["p1", "PGA", "p2", "PGF", "p3", "PGE"], ["w1", "GA", "w2", "GF", "w3", "w4", "GE"], GROUPS),
}

# ---------------------------------------------------------------- sources
# tier: pin = a pinned row (a workspace at the band's top level, or a member pinned inside its group); free = an
# unpinned row; pgroup / group = a group at the top level of the band / of the list.
SOURCES = [
    ("W", "plain workspace", ["w2"]),
    ("Wg", "member of a group", ["b3"]),
    ("Wp", "member of a pinned group", ["a3"]),
    ("Wg*", "PINNED member of a group", ["b1"]),
    ("Wp*", "PINNED member of a pinned group", ["a1"]),
    ("P", "pinned workspace", ["p2"]),
    ("G", "group, open", ["GA"]),
    ("Gf", "group, folded", ["GF"]),
    ("PG", "pinned group, open", ["PGA"]),
    ("PGf", "pinned group, folded", ["PGF"]),
    ("M2", "2 rows, one tier (w2 + member b3)", ["w2", "b3"]),
    ("Mb", "2 pinned workspaces (p1 + p3)", ["p1", "p3"]),
    ("Mq", "a member of a pinned group and a plain workspace (a3 + w2)", ["a3", "w2"]),
    ("Mp", "a PINNED member and a plain member of one group (b1 + b3)", ["b1", "b3"]),
    ("Mx", "mixed tiers (p2 + w2)", ["p2", "w2"]),
]

# ---------------------------------------------------------------- aims: (id, fixture, row, part, words)
# part: upper/lower half of a row; top/mid/bottom of a header (quarters and the middle band); under = at or
# under the row's bottom edge; zone = the empty area under the list.
AIMS = [
    ("list.ws.before", "base", "w3", "upper", "before a plain workspace"),
    ("list.ws.after", "base", "w3", "lower", "after a plain workspace"),
    ("band.ws.before", "base", "p2", "upper", "before a pinned workspace (it follows an open pinned group: after that group, outside it)"),
    ("band.ws.after", "base", "p2", "lower", "after a pinned workspace"),
    ("list.group.before", "base", "GA", "top", "before a group (header, top quarter)"),
    ("list.group.after", "base", "w2", "upper", "after an open group, outside it (upper half of the row that follows)"),
    ("band.group.before", "base", "PGA", "top", "before a pinned group (header, top quarter)"),
    ("group.header", "base", "GA", "mid", "onto an open group's header (middle)"),
    ("group.first", "base", "GA", "bottom", "first inside an open group (header, bottom quarter)"),
    ("group.pinrun", "base", "b2", "upper", "between two PINNED members of a group"),
    ("group.pinrun.end", "base", "b3", "upper", "between a group's last PINNED member and its first plain one"),
    ("group.mid", "base", "b4", "upper", "middle inside an open group"),
    ("group.last", "base", "b4", "lower", "last inside an open group (a row follows the group)"),
    ("group.last.under", "base", "b4", "under", "the strip under an open group's last member, before the next row"),
    ("pgroup.header", "base", "PGA", "mid", "onto an open pinned group's header (middle)"),
    ("pgroup.first", "base", "PGA", "bottom", "first inside an open pinned group"),
    ("pgroup.pinrun", "base", "a2", "upper", "between two PINNED members of a pinned group"),
    ("pgroup.pinrun.end", "base", "a3", "upper", "between a pinned group's last PINNED member and its first plain one"),
    ("pgroup.mid", "base", "a4", "upper", "middle inside an open pinned group"),
    ("pgroup.last", "base", "a4", "lower", "last inside an open pinned group (a pinned row follows)"),
    ("pgroup.last.under", "base", "a4", "under", "the strip under an open pinned group's last member, before the next pinned row"),
    ("folded.before", "base", "GF", "top", "before a folded group (header, top quarter)"),
    ("folded.into", "base", "GF", "mid", "into a folded group (header, middle)"),
    ("folded.after", "base", "GF", "bottom", "after a folded group (header, bottom quarter)"),
    ("pfolded.before", "base", "PGF", "top", "before a folded pinned group"),
    ("pfolded.into", "base", "PGF", "mid", "into a folded pinned group"),
    ("pfolded.after", "base", "PGF", "bottom", "after a folded pinned group"),
    ("empty.bottom", "base", "GE", "bottom", "the lower quarter of an open empty group's header"),
    ("empty.header", "base", "GE", "mid", "onto an open empty group's header"),
    ("pempty.header", "base", "PGE", "mid", "onto an open empty pinned group's header"),
    ("band.end.ws", "base", "p3", "lower", "end of the band (it ends with a pinned workspace)"),
    ("list.top", "base", "w1", "upper", "top of the list (first row under the band)"),
    ("top.of.all", "base", "p1", "upper", "top of the sidebar (above the first pinned row)"),
    ("list.end.ws", "base", "w4", "lower", "end of the list (it ends with a workspace)"),
    ("list.end.ws.under", "base", "w4", "under", "under the list's last row (a workspace)"),
    ("zone", "base", None, "zone", "the empty zone under the list"),
    ("band.end.open.last", "ends-open", "a4", "lower", "last inside the open pinned group that ends the band"),
    ("band.end.open.under", "ends-open", "a4", "under", "the strip under the last member of the open pinned group that ends the band"),
    ("list.end.open.last", "ends-open", "b4", "lower", "last inside the open group that ends the list"),
    ("list.end.open.under", "ends-open", "b4", "under", "the strip under the last member of the open group that ends the list"),
    ("zone.open", "ends-open", None, "zone", "the empty zone, list ends with an open group"),
    ("band.end.folded", "ends-folded", "PGF", "bottom", "end of the band (it ends with a folded pinned group)"),
    ("list.end.folded", "ends-folded", "GF", "bottom", "end of the list (it ends with a folded group)"),
    ("band.end.empty", "ends-empty", "PGE", "under", "end of the band (under the open empty pinned group that ends it)"),
    ("list.end.empty", "ends-empty", "GE", "under", "end of the list (under the open empty group that ends it)"),
    ("list.top.open", "ends-open", "w1", "upper", "top of the list, the band ends with an open pinned group"),
    ("list.top.folded", "ends-folded", "w1", "upper", "top of the list, the band ends with a folded pinned group"),
    ("list.top.empty", "ends-empty", "w1", "upper", "top of the list, the band ends with an open empty pinned group"),
]

# ---------------------------------------------------------------- the model
def container_of(doc, key):
    """(container, is_group) of a top-level row or member."""
    for c in ("band", "list"):
        if key in doc[c]:
            return c
    for g, body in doc["groups"].items():
        if key in body["members"]:
            return g
    raise KeyError(key)

def top_of(doc, container):
    """The top-level container (band or list) a container is in."""
    return container if container in ("band", "list") else container_of(doc, container)

def entries(doc, container):
    return doc[container] if container in ("band", "list") else doc["groups"][container]["members"]

def is_group(doc, key):
    return key in doc["groups"]

def rows(doc):
    """The drawn rows top to bottom: (key, kind, container). An open empty group draws its header alone."""
    out = []
    for c in ("band", "list"):
        for key in doc[c]:
            if is_group(doc, key):
                body = doc["groups"][key]
                out.append((key, "group", c))
                if not body["folded"]:
                    out += [(m, "ws", key) for m in body["members"]]
            else:
                out.append((key, "ws", c))
    return out

def tier(doc, key):
    """pin: a pinned row (a workspace at the band's top level, or a member pinned inside its group).
    free: an unpinned row. pgroup / group: a group at the top level of the band / of the list."""
    c = container_of(doc, key)
    if is_group(doc, key):
        return "pgroup" if c == "band" else "group"
    if c == "band":
        return "pin"
    if c != "list" and key in doc["groups"][c]["pinned"]:
        return "pin"
    return "free"

def last_row_of(doc, key):
    """The last drawn row of a top-level entry (itself, or an open group's last member)."""
    if is_group(doc, key) and not doc["groups"][key]["folded"]:
        m = doc["groups"][key]["members"]
        return m[-1] if m else key
    return key

def aimed_place(doc, row, part):
    """What the aimed position means with no tier rule: (container, anchor) and the drawn gap it is at.

    anchor: ("before", id) | ("after", id) | ("end",) | ("start",). The gap is the index of the drawn row the
    dropped row would sit above (len(rows) = under everything)."""
    drawn = rows(doc)
    keys = [r[0] for r in drawn]
    if part == "zone":
        return ("list", ("end",)), len(drawn)
    i = keys.index(row)
    c = container_of(doc, row)
    if is_group(doc, row):
        body = doc["groups"][row]
        if part == "top":
            return (c, ("before", row)), i
        if part == "mid":
            return (row, ("end",)), i + 1 + (0 if body["folded"] else len(body["members"]))
        if part == "bottom":
            if body["folded"]:
                return (c, ("after", row)), i + 1
            return (row, ("start",)), i + 1
    if part == "upper":
        return (c, ("before", row)), i
    if part == "lower":
        return (c, ("after", row)), i + 1
    if part == "under":
        # The strip under a row, before the next one. Under a group's last member it is still inside the group's
        # frame: last in the group (A3). Under an open empty group's header it is outside: after the group.
        return (c, ("after", row)), i + 1
    raise ValueError(part)

def without(doc, dragged):
    d = copy.deepcopy(doc)
    for key in dragged:
        c = container_of(d, key)
        entries(d, c).remove(key)
    return d

def resolve(d, place):
    """(container, index) of a place in a document the dragged rows were taken out of; None when its anchor moved."""
    container, anchor = place
    items = entries(d, container)
    if anchor[0] == "start":
        return container, 0
    if anchor[0] == "end":
        return container, len(items)
    if anchor[1] not in items:
        return None
    at = items.index(anchor[1])
    return container, at + (1 if anchor[0] == "after" else 0)

def run(d, group, dragged_pinned=()):
    """How many pinned members head a group (of the members that stay)."""
    body = d["groups"][group]
    return len([m for m in body["members"] if m in body["pinned"]])

def legal(doc, d, dragged, spot):
    """Whether every dragged row may rest at (container, index): a drag keeps a row's pin.

    Pinned rows rest among pinned rows: the band's top level, and any group's pinned members. Unpinned rows rest
    among unpinned rows: the list's top level, and any group under its pinned members. A group rests at the top
    level of its own tier and never inside a group."""
    container, index = spot
    tiers = {tier(doc, k) for k in dragged}
    if container not in ("band", "list") and doc["groups"][container]["folded"] and tiers <= {"pin", "free"} and len(tiers) == 1:
        # A folded group shows no place inside: its header takes the drop and the row goes to the end of its own run.
        return index == (run(d, container) if tiers == {"pin"} else len(entries(d, container)))
    if tiers == {"pgroup"}:
        return container == "band"
    if tiers == {"group"}:
        return container == "list"
    if tiers == {"pin"}:
        return container == "band" or (container != "list" and index <= run(d, container))
    if tiers == {"free"}:
        return container == "list" or (container != "band" and index >= run(d, container))
    return False                    # pinned rows and unpinned rows in one drag

def gap_of(d_rows_doc, spot):
    """The drawn gap of (container, index) in a document."""
    drawn = rows(d_rows_doc)
    keys = [r[0] for r in drawn]
    container, index = spot
    items = entries(d_rows_doc, container)
    if index < len(items):
        return keys.index(items[index])
    if container in ("band", "list"):
        if items:
            return keys.index(last_row_of(d_rows_doc, items[-1])) + 1
        return 0 if container == "band" else len([r for r in drawn if top_of(d_rows_doc, r[2]) == "band" or r[2] == "band"])
    body = d_rows_doc["groups"][container]
    head = keys.index(container)
    if body["folded"]:
        return head + 1
    return head + 1 + len(body["members"]) if not items else keys.index(items[-1]) + 1

def spots(d):
    out = []
    for c in ["band", "list"] + list(d["groups"]):
        n = len(entries(d, c))
        # A folded group shows one place: its header takes the drop and the row goes last.
        folded = c in d["groups"] and d["groups"][c]["folded"]
        for i in (sorted({run(d, c), n}) if folded else range(n + 1)):
            out.append((c, i))
    return out

def place_rows(doc, dragged, spot):
    """The document after the dragged rows rest at `spot` (a legal place of the document without them)."""
    d = without(doc, dragged)
    container, index = spot
    moved = order_drawn(doc, dragged)
    pinned = bool(moved) and tier(doc, moved[0]) == "pin"
    for g, body in d["groups"].items():
        body["pinned"] = [m for m in body["pinned"] if m in body["members"]]
    entries(d, container)[index:index] = moved
    if pinned and container not in ("band", "list"):
        d["groups"][container]["pinned"] += moved      # it is a pinned member there
    return d

def order_drawn(doc, dragged):
    keys = [r[0] for r in rows(doc)]
    # A folded group's members are not drawn: they travel with their group.
    return sorted(dragged, key=lambda k: keys.index(k) if k in keys else 10**6)

def snapshot(d):
    return {
        "band": d["band"], "list": d["list"],
        "groups": {g: b["members"] for g, b in d["groups"].items()},
        "pinned_in_group": sorted(m for b in d["groups"].values() for m in b["pinned"]),
    }

def words(doc, d_after, dragged, spot):
    container, index = spot
    where = {"band": "band", "list": "list"}.get(container, container)
    items = entries(d_after, container)
    moved = [k for k in order_drawn(doc, dragged) if k in items]
    first = items.index(moved[0]) if moved else index
    return f"{where} {first + 1}/{len(items)}"

def cell(doc, dragged, row, part):
    place, gap = aimed_place(doc, row, part)
    d = without(doc, dragged)
    own = set(dragged)
    for k in dragged:
        if is_group(doc, k):
            own |= set(doc["groups"][k]["members"])
    result = {"aimed": {"container": place[0], "anchor": list(place[1])}}
    tiers = {tier(doc, k) for k in dragged}
    if len(tiers) > 1:
        return dict(result, verdict="refused", code="xx", why="pinned rows and unpinned rows do not move in one drag", after=snapshot(doc))
    if row in own:
        return dict(result, verdict="stays", code="=", after=snapshot(doc))
    spot = resolve(d, place)
    if spot is None:   # its anchor is a dragged row: beside itself
        return dict(result, verdict="stays", code="=", after=snapshot(doc))
    verdict, code, why = "lands", "ok", None
    if not legal(doc, d, dragged, spot):
        spot, code, why = redirect(doc, d, dragged, place, spot, row, part)
        verdict = "redirected" if spot else "refused"
    if spot is None:
        return dict(result, verdict="refused", code="x", why=why, after=snapshot(doc))
    after = place_rows(doc, dragged, spot)
    out = dict(result, verdict=verdict, code=code, rests={"container": spot[0], "index": spot[1]}, after=snapshot(after))
    if why:
        out["why"] = why
    if snapshot(after) == snapshot(doc):
        out["verdict"] = "stays" if verdict == "lands" else "redirected-stays"
    else:
        out["where"] = words(doc, after, dragged, spot)
    return out

PART_AT = {"upper": 0.25, "lower": 0.75, "top": 0.125, "mid": 0.5, "bottom": 0.875, "under": 1.0}

def pointer_at(doc, row, part):
    """Where the pointer is, in drawn rows from the top (row i spans i..i+1)."""
    keys = [r[0] for r in rows(doc)]
    if part == "zone":
        return len(keys) + 3.0
    return keys.index(row) + PART_AT[part]

def block_of(doc, group):
    """The drawn rows [low, high) of a group: its header and what it shows under it."""
    keys = [r[0] for r in rows(doc)]
    low = keys.index(group)
    body = doc["groups"][group]
    return low, low + 1 + (0 if body["folded"] else len(body["members"]))

def redirect(doc, d, dragged, place, spot, row, part):
    """Where a drop goes that its aimed place refuses: (spot, code, why). (None, code, why) = refused.

    c: the same group, on the row's own side of the group's pinned members. g: beside the whole group.
    s: the same slot, read for this kind of row. n: the nearest place that takes it, within two rows."""
    container, index = spot
    tiers = {tier(doc, k) for k in dragged}
    has_group = bool(tiers & {"group", "pgroup"})
    at = pointer_at(doc, row, part)
    inside = container not in ("band", "list")
    # c: aimed into a group (its header), or an unpinned row aimed among a group's pinned members: it rests in
    # that group, on its own side of the pinned members (for a raw move this is the reducer's `pinned_side`).
    if inside and not has_group and (row == container or tiers == {"free"}):
        side = (container, run(d, container))
        if legal(doc, d, dragged, side):
            if tiers == {"free"}:
                return side, "c", "an unpinned row rests under the group's pinned members"
            return side, "c", "a pinned row dropped onto a group joins its pinned members"
    # g: a group over a group: before or after the whole group, by the half of its block.
    if inside and has_group and container in entries(d, top_of(d, container)):
        top = top_of(d, container)
        low, high = block_of(doc, container)
        side = (top, entries(d, top).index(container) + (0 if at < (low + high) / 2 else 1))
        if legal(doc, d, dragged, side):
            return side, "g", "beside the whole group (a drag does not nest a group)"
    # s: the slot between the band and the list is the band's end for a pinned row, the list's top for an unpinned one.
    band_rows = len([r for r in rows(doc) if r[2] == "band" or top_of(doc, r[2]) == "band"])
    _, gap = aimed_place(doc, row, part)
    if gap == band_rows and container in ("band", "list"):
        other = ("list", 0) if container == "band" else ("band", len(entries(d, "band")))
        if legal(doc, d, dragged, other):
            return other, "s", "the slot under the band is the band's end for a pinned row and the list's top for an unpinned one"
    # s: a place that takes it lies on the very line the pointer aims at: the same slot, read for this kind of row.
    # n: else the nearest place that takes it, within two rows (the upper one on a tie).
    best = None
    for cand in spots(d):
        if not legal(doc, d, dragged, cand):
            continue
        line = gap_of_original(doc, d, dragged, cand)
        if abs(line - gap) < 1e-9:
            return cand, "s", "this slot has one meaning for this kind of row"
        dist = abs(line - at)
        if best is None or dist < best[0] - 1e-9:
            best = (dist, cand)
    if best and best[0] <= 2.0:
        return best[1], "n", "the nearest place that takes it, within two rows"
    return None, "x", "a drag keeps a row's pin: no place within two rows takes it"

def gap_of_original(doc, d, dragged, spot):
    """Where a spot of the document without the dragged rows is, in the ORIGINAL drawn rows (row i spans i..i+1)."""
    drawn = [r[0] for r in rows(doc)]
    container, index = spot
    items = entries(d, container)
    if container not in ("band", "list"):
        body = doc["groups"][container]
        head = drawn.index(container)
        if body["folded"] or not body["members"]:
            return head + 0.5                      # no place is drawn inside: its header takes the drop
        if index < len(items):
            return drawn.index(items[index])
        if items:
            return drawn.index(items[-1]) + 1
        return head + 1 + len(body["members"])
    if index < len(items):
        return drawn.index(items[index])
    if items:
        return drawn.index(last_row_of(doc, items[-1])) + 1
    if container == "band":
        return 0
    return len([r for r in rows(doc) if r[2] == "band" or top_of(doc, r[2]) == "band"])

def build():
    cells = []
    for aim_id, fixture, row, part, aim_words in AIMS:
        doc = FIXTURES[fixture]
        for src, src_words, dragged in SOURCES:
            c = cell(doc, dragged, row, part)
            cells.append({"id": f"{src}@{aim_id}", "source": src, "aim": aim_id, "fixture": fixture, "drag": dragged,
                          "row": row, "part": part, **c})
    return cells

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--json"); ap.add_argument("--grid")
    a = ap.parse_args()
    cells = build()
    doc = {
        "schema": "sidebar-dnd-matrix-v1",
        "fixtures": {name: {"band": f["band"], "list": f["list"],
                            "groups": {g: {"members": b["members"], "pinned": b["pinned"], "folded": b["folded"]} for g, b in f["groups"].items()}}
                     for name, f in FIXTURES.items()},
        "sources": [{"id": s, "words": w, "drag": d} for s, w, d in SOURCES],
        "aims": [{"id": i, "fixture": f, "row": r, "part": p, "words": w} for i, f, r, p, w in AIMS],
        "cells": cells,
    }
    if a.json:
        # One cell per line; a cell whose drop moves nothing carries no `after`.
        for c in cells:
            if c["after"] == snapshot(FIXTURES[c["fixture"]]):
                del c["after"]
        head = {k: v for k, v in doc.items() if k != "cells"}
        text = json.dumps(head, indent=1, sort_keys=True)
        lines = ",\n".join("  " + json.dumps(c, sort_keys=True, separators=(",", ":")) for c in cells)
        text = text[:-2] + ',\n "cells": [\n' + lines + "\n ]\n}\n"
        json.loads(text)
        with open(a.json, "w") as f:
            f.write(text)
    if a.grid:
        by = {(c["source"], c["aim"]): c for c in cells}
        def show(c):
            v, code = c["verdict"], c["code"]
            if v == "lands":
                return "ok " + c["where"]
            if v == "stays":
                return "="
            if v == "redirected":
                return f"→{code} " + c["where"]
            if v == "redirected-stays":
                return f"→{code} ="
            return "✗✗" if code == "xx" else "✗"
        out = []
        for title, cols in (("One row dragged", [s for s in SOURCES if not s[0].startswith("M")]),
                            ("Several rows dragged", [s for s in SOURCES if s[0].startswith("M")])):
            out.append(f"### {title}\n")
            out.append("| # | Aimed at | " + " | ".join(f"**{s}**" for s, _, _ in cols) + " |")
            out.append("|---|---|" + "---|" * len(cols))
            for n, (aim_id, fixture, row, part, aim_words) in enumerate(AIMS, 1):
                out.append(f"| {n} | {aim_words} `{aim_id}` | " + " | ".join(show(by[(s, aim_id)]) for s, _, _ in cols) + " |")
            out.append("")
        with open(a.grid, "w") as f:
            f.write("\n".join(out) + "\n")
    counts = {}
    for c in cells:
        counts[c["verdict"] + ":" + c["code"]] = counts.get(c["verdict"] + ":" + c["code"], 0) + 1
    print(len(cells), "cells", dict(sorted(counts.items())))

if __name__ == "__main__":
    main()
