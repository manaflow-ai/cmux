"""Pure RC replay planner. Inputs are prevalidated evidence from a trusted reader.
No input parser, artifact access, dispatch, approval or publication capability.
"""

import re
from dataclasses import dataclass, fields

STAGES = ("compile", "prepare", "sign", "notarize", "smoke", "publish")
ARCHES = ("arm64", "x86_64", "universal")


@dataclass(frozen=True)
class Candidate:
    source: str
    tag: str
    version: str
    build: str
    run: int


@dataclass(frozen=True)
class Pin:
    attempt: int
    id: int
    archive: str
    payload: str


@dataclass(frozen=True)
class Receipt:
    candidate: Candidate
    arch: str
    stage: str
    pin: Pin
    parent: Pin | None
    name: str
    valid: bool
    status: str
    submission: str
    slices: tuple[str, ...]
    launches: tuple[str, ...]


def artifact_name(c, arch, stage, pins):
    attempt = pins[stage].attempt
    if stage == "compile":
        return "cmux-nightly-unsigned-app"
    if stage == "prepare":
        return f"cmux-rc-prepared-app-{arch}-{c.source[:7]}"
    if stage == "sign":
        return f"cmux-rc-signed-app-{arch}-{c.source}-{c.tag}-{c.version}-{c.build}-{attempt}"
    if stage == "notarize":
        return f"cmux-nightly-variant-{arch}-{c.source}-{attempt}"
    if stage == "smoke":
        return f"cmux-nightly-tested-{arch}-{c.source}-{pins['sign'].attempt}-{attempt}"
    if stage == "publish":
        return ""  # external publisher record, never a prepare artifact
    raise ValueError(stage)


def positive(x):
    return type(x) is int and x > 0


def hex_digest(s, length=64):
    return type(s) is str and len(s) == length and re.fullmatch("[0-9a-f]+", s)


def lane(c, start, arch, pins, records):
    reuse = []
    previous = None
    ids = set()
    for i, stage in enumerate(STAGES):

        def blocked(field, stage=stage):
            return {"next": "blocked", "reuse": reuse, "error": f"{arch}/{stage}/{field}"}

        if stage not in pins and stage not in records:
            if i < start or any(s in pins or s in records for s in STAGES[i + 1 :]):
                return blocked("pin")
            action = stage
            if stage == "publish":
                action = "publisher-review" if start == i else "verified"
            return {"next": action, "reuse": reuse, "input": previous}
        pin = pins.get(stage)
        r = records.get(stage)
        if not isinstance(pin, Pin):
            return blocked("pin")
        if not isinstance(r, Receipt):
            return blocked(f"receipt/{pin.id}")
        if not isinstance(r.candidate, Candidate):
            return blocked("candidate")
        for field in fields(c):
            want, got = getattr(c, field.name), getattr(r.candidate, field.name)
            if type(got) is not type(want) or got != want:
                return blocked(field.name)
        if r.arch != arch or r.stage != stage:
            return blocked("arch" if r.arch != arch else "stage")
        expected = ("arm64", "x86_64") if arch == "universal" else (arch,)
        if r.slices != expected and not (stage == "compile" and r.slices == ("arm64", "x86_64")):
            return blocked("slices")
        if r.valid is not True:
            return blocked("trust-or-expiry")
        if not isinstance(r.pin, Pin):
            return blocked("pin")
        for field in fields(pin):
            want, got = getattr(pin, field.name), getattr(r.pin, field.name)
            valid = positive(want) if field.name in ("id", "attempt") else hex_digest(want)
            if not valid or type(got) is not type(want) or got != want:
                return blocked(field.name)
        if pin.id in ids:
            return blocked("id")
        if previous != r.parent:
            return blocked("parent")
        if previous and pin.attempt < previous.attempt:
            return blocked("attempt")
        if r.name != artifact_name(c, arch, stage, pins):
            return blocked("name")
        if stage == "notarize":
            if pin.attempt != pins["sign"].attempt:
                return blocked("signer-attempt")
            if not isinstance(r.submission, str) or not r.submission.strip():
                return blocked("submission")
            if r.status != "accepted":
                return blocked("submission-status")
        elif r.status != "success":
            return blocked("status")
        if stage in ("smoke", "publish") and pin.payload != previous.payload:
            return blocked("payload")
        if stage == "smoke" and r.launches != expected:
            return blocked("launches")
        ids.add(pin.id)
        previous = pin
        reuse.append(stage)
    return {"next": "complete", "reuse": reuse}


def select(candidate, resume_from, lanes):
    """Return the first unverified stage per requested lane, or the precise blocker."""
    if resume_from not in STAGES or not lanes or set(lanes) - set(ARCHES):
        raise ValueError("explicit stage and architecture set required")
    c = candidate
    if not (
        hex_digest(c.source, 40)
        and c.tag == "rc"
        and positive(c.run)
        and isinstance(c.version, str)
        and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[-.][0-9A-Za-z.-]+)?", c.version)
        and isinstance(c.build, str)
        and re.fullmatch("[1-9][0-9]*", c.build)
    ):
        raise ValueError("invalid pinned RC identity")
    out = {}
    owners = {}
    for arch, (pins, records) in lanes.items():
        if (set(pins) | set(records)) - set(STAGES):
            raise ValueError(f"{arch}/unknown-stage")
        out[arch] = lane(c, STAGES.index(resume_from), arch, pins, records)
        for stage in out[arch]["reuse"]:
            owners.setdefault(pins[stage].id, []).append((arch, stage))
    for entries in owners.values():
        # One fat unsigned archive can supply several lanes before preparation.
        if (
            all(stage == "compile" for _, stage in entries)
            and len({(lanes[a][0][stage], lanes[a][1][stage].slices) for a, stage in entries}) == 1
        ):
            continue
        if len(entries) > 1:
            for arch, stage in entries:
                out[arch] = {"next": "blocked", "reuse": [], "error": f"{arch}/{stage}/duplicate-id"}
    if resume_from == "publish" and any(p["next"] == "blocked" for p in out.values()):
        for p in out.values():
            if p["next"] == "publisher-review":
                p["next"] = "hold"
    return out
