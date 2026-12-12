"""Runtime-token artifact ZIP reuse via the existing owned-Mac cache and opt-in LAN.

The caller must first authorize the exact artifact and validate its recorded
size and digest. The store is acceleration only: its bytes are never authority.
"""
from __future__ import annotations

import hashlib
import math
import os
import re
import stat
import tempfile
from dataclasses import replace
from pathlib import Path

CONTRACT = hashlib.sha256(b"cmux-runtime-artifact-zip-v1").hexdigest()
MAX_BYTES = 20 * 1024**3
MAX_LAN_SECONDS = 90.0
LOCAL_ATTEMPT_LOOKBACK = 4


def _positive(value, maximum):
    if type(value) not in (int, str):
        return None
    raw = str(value)
    if not re.fullmatch(r"[0-9]{1,20}", raw):
        return None
    value = int(raw)
    return value if 0 < value <= maximum else None


def _verified(path: Path, size: int, digest: str, cancelled) -> bool:
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != size:
            return False
        sha = hashlib.sha256()
        with path.open("rb") as handle:
            for data in iter(lambda: handle.read(1 << 20), b""):
                if cancelled():
                    return False
                sha.update(data)
        return not cancelled() and sha.hexdigest() == digest
    except OSError:
        return False


def auto_local_cache(name: str, env=None) -> bool:
    """Only the two exact RC verifier jobs get default local-only reuse."""
    env = os.environ if env is None else env
    if (env.get("GITHUB_REPOSITORY") != "manaflow-ai/cmux"
            or env.get("CMUX_RC_RUNTIME_LOCAL_CACHE", "").lower() == "off"
            or not env.get("GITHUB_REF", "").startswith(("refs/heads/rc/", "refs/heads/rc-dry/"))):
        return False
    job = env.get("GITHUB_JOB", "")
    if job == "verify-signed-nightly":
        return bool(re.fullmatch(
            r"cmux-rc-signed-app-(?:arm64|x86_64|universal)-[a-f0-9]{6,40}", name))
    if job == "verify-final-dmg-nightly":
        return bool(re.fullmatch(r"cmux-nightly-variant-(?:arm64|x86_64|universal)", name))
    return False


class RuntimeLan:
    def __init__(self, cache, peer, helper, identity, size):
        self.cache, self.peer, self.helper = cache, peer, helper
        self.identity, self.size = identity, size

    @classmethod
    def configured(cls, artifact, repo, env=None):
        env = os.environ if env is None else env
        # Only the release pipeline's explicitly enabled, trusted owned Macs.
        if repo != "manaflow-ai/cmux" or env.get("GITHUB_REPOSITORY") != repo:
            return None
        name = artifact.get("name", "")
        if not isinstance(name, str) or not re.fullmatch(
            r"cmux-(?:[a-z0-9-]+-signed-app-(?:arm64|x86_64|universal)-[a-f0-9]{6,40}|nightly-variant-(?:arm64|x86_64|universal))",
            name,
        ):
            return None
        digest = artifact.get("digest")
        revision = env.get("GITHUB_SHA", "")
        size = _positive(artifact.get("size_in_bytes"), MAX_BYTES)
        artifact_id = _positive(artifact.get("id"), 2**63 - 1)
        run_id = _positive(env.get("GITHUB_RUN_ID"), 2**63 - 1)
        attempt = _positive(env.get("GITHUB_RUN_ATTEMPT", "1"), 2**31 - 1)
        if not (isinstance(digest, str) and re.fullmatch(r"sha256:[a-f0-9]{64}", digest)
                and re.fullmatch(r"[a-f0-9]{40}", revision) and size and artifact_id and run_id and attempt):
            return None
        try:
            import node_product_cache as cache
            import peer_product_source as peer
            helper = peer.lan_helper(env=env)
            if helper is None:
                return None
            identity = cache.Identity(
                repository=repo, artifact_id=artifact_id, provider_digest=digest[7:],
                archive_digest=digest[7:], product_contract=CONTRACT, source_revision=revision,
                producer_run_id=run_id, producer_run_attempt=attempt,
            )
            return cls(cache, peer, helper, identity, size)
        except (ImportError, OSError, ValueError, TypeError):
            return None

    def restore(self, archive: Path, *, timeout: float, cancelled, allow_peer: bool = True) -> str:
        """Return local/lan on a verified hit, else a miss with no archive written."""
        if not math.isfinite(timeout) or timeout <= 0 or cancelled() or archive.exists():
            return ""
        with tempfile.TemporaryDirectory(prefix="runtime-lan-", dir=archive.parent) as raw:
            destination = Path(raw) / "materialized"
            try:
                store = self.cache.configured_existing_store()
                if store is not None:
                    # The artifact ID and digest have already been authorized
                    # for this exact run. A consumer retry may read an earlier
                    # attempt's cache entry only with that same complete identity.
                    # Probe a bounded number of exact keys, never scan the store.
                    attempt = self.identity.producer_run_attempt
                    for prior in range(attempt, max(0, attempt - LOCAL_ATTEMPT_LOOKBACK), -1):
                        if cancelled():
                            return ""
                        exact = replace(self.identity, producer_run_attempt=prior)
                        if not store.entry(exact.key()).is_dir():
                            continue
                        destination = Path(raw) / f"local-{prior}"
                        try:
                            with self.peer.open_local_object(
                                store, exact.key(), draining=cancelled
                            ) as local:
                                self.cache._materialize(local.path, destination)
                            candidate = destination / self.cache.ARCHIVE_NAME
                            if _verified(candidate, self.size, self.identity.archive_digest, cancelled):
                                candidate.rename(archive)
                                return "local"
                        except (OSError, ValueError, self.peer.PeerUnavailable):
                            pass
                if cancelled() or not allow_peer:
                    return ""
                # A distinct destination avoids a failed local materialization
                # colliding with the existing helper's no-replace rule.
                destination = Path(raw) / "peer"
                result = self.peer.lan_fetch_exact(
                    self.identity, destination, self.helper,
                    timeout=min(timeout, MAX_LAN_SECONDS),
                )
                candidate = destination / self.cache.ARCHIVE_NAME
                if result.get("hit") and _verified(candidate, self.size, self.identity.archive_digest, cancelled):
                    candidate.rename(archive)
                    return "lan"
            except (OSError, ValueError, TypeError, self.peer.PeerUnavailable):
                pass
        return ""

    def seed(self, archive: Path, *, cancelled) -> None:
        """Retain an authorized verified ZIP for subsequent consumers and retries."""
        if cancelled():
            return
        try:
            if archive.stat().st_size != self.size:
                return
            store = self.cache.configured_store()
            # seed_nightly deliberately accepts opaque archives with exact SHA
            # instead of requiring app-host tar receipts. The ZIP has its own
            # distinct contract; the normal artifact extractor still validates it.
            result = self.cache.seed_nightly(store, self.identity, archive, budget=self.cache.budget_bytes())
            if result.get("status") == "seeded":
                print("runtime artifact: retained verified ZIP in owned-Mac cache")
        except (OSError, ValueError, TypeError):
            pass
