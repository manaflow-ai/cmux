"""Match a pinned RC release asset to the existing final-DMG checksum receipt.

The caller supplies authenticated GitHub run-attempt, verifier job and release
asset responses, and the tested-<variant>.sha256 from that job. The checksum
file itself has no source or job identity. Never take the pin from that file
or resolve a moving feed here.

This checks evidence for retaining RC bytes only. It does not authenticate
the caller's inputs, verify a local download, prove native execution, or
authorize signing or publishing under another channel's identity.
"""
from dataclasses import dataclass
import re


@dataclass(frozen=True)
class RCDMG:
    branch: str
    source_sha: str
    build: str
    variant: str
    run_id: int
    verifier_attempt: int
    verifier_job_id: int
    asset_id: int
    sha256: str


def matches_tested_dmg(pin: RCDMG, *, run: dict, job: dict, asset: dict, tested: str) -> bool:
    """Compare the pinned verifier attempt, even if a later run attempt exists.

    A later, independent delta or summary failure does not erase the completed
    verifier. The build suffix is not the verifier attempt.
    """
    if not all(isinstance(row, dict) for row in (run, job, asset)):
        return False
    if not all(type(n) is int and n > 0 for n in
               (pin.run_id, pin.verifier_attempt, pin.verifier_job_id, pin.asset_id)):
        return False
    if not all(isinstance(s, str) for s in
               (pin.branch, pin.source_sha, pin.build, pin.sha256, tested)):
        return False
    if not (re.fullmatch(r"rc/[^\s]+", pin.branch)
            and re.fullmatch(r"[0-9a-f]{40}", pin.source_sha)
            and re.fullmatch(r"[1-9][0-9]{0,19}", pin.build)
            and re.fullmatch(r"[0-9a-f]{64}", pin.sha256)
            and pin.variant in ("arm64", "x86_64", "universal")):
        return False

    def contains(row, **fields):
        return all(type(row.get(k)) is type(v) and row[k] == v for k, v in fields.items())

    for field in ("repository", "head_repository"):
        repo = run.get(field)
        if not isinstance(repo, dict) or repo.get("full_name") != "manaflow-ai/cmux":
            return False
    revision = dict(head_sha=pin.source_sha, head_branch=pin.branch, run_attempt=pin.verifier_attempt)
    if not contains(run, **revision, id=pin.run_id, event="push", path=".github/workflows/nightly.yml"):
        return False
    if not contains(job, **revision, id=pin.verifier_job_id, run_id=pin.run_id,
                    name=f"Verify final nightly DMG ({pin.variant})",
                    status="completed", conclusion="success"):
        return False

    prefix = f"cmux-rc-macos-{pin.variant}"
    immutable = f"{prefix}-{pin.build}.dmg"
    if not contains(asset, id=pin.asset_id, name=immutable, state="uploaded",
                    url=f"https://api.github.com/repos/manaflow-ai/cmux/releases/assets/{pin.asset_id}",
                    digest=f"sha256:{pin.sha256}"):
        return False
    # verify-final-dmg.sh emits two independently checked names. Both rows
    # must agree at verification time. Never look up today's rolling alias.
    rows = tested.splitlines()
    return len(rows) == 2 and set(rows) == {
        f"{pin.sha256}  {immutable}", f"{pin.sha256}  {prefix}.dmg",
    }
