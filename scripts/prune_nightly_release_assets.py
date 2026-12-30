#!/usr/bin/env python3

from __future__ import annotations

import argparse
from collections import defaultdict
from dataclasses import dataclass
from functools import lru_cache
import http.client
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
from urllib.parse import urlsplit
import urllib.request


DEFAULT_NAME_PREFIX = "cmux-nightly-macos-"
# The cmux-next release source archive (nightly.yml, "Publish the cmux-next
# source archive"). Each nightly-next app's MPL-2.0 source offer names
# cmux-next-source-<build>.tar.gz, so the archive belongs to <build> and goes
# only together with that build's app assets, never on its own and never by
# age. Channel-independent like the daemon assets: other channels have none.
SOURCE_ARCHIVE_PATTERN = re.compile(r"^cmux-next-source-(?P<build>\d+)\.tar\.gz$")
_DEFAULT_URLOPEN = urllib.request.urlopen
_PROXY_ENV_VARS = ("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy")
_HTTP_LOCAL = threading.local()


def is_source_archive(name: str) -> bool:
    if not (name.startswith("cmux-next-source-") and name.endswith(".tar.gz")):
        return False
    mid = name[17:-7]
    if mid and mid.isascii() and mid.isdigit():
        return True
    return SOURCE_ARCHIVE_PATTERN.match(name) is not None


@lru_cache(maxsize=16)
def _immutable_asset_patterns_tuple(name_prefix: str) -> tuple[re.Pattern[str], ...]:
    prefix = re.escape(name_prefix)
    patterns = [
        re.compile(rf"^{prefix}(?P<build>\d+)\.dmg$"),
        re.compile(rf"^{prefix}(?:arm64|x86_64|universal)-(?P<build>\d+)\.dmg$"),
        # Sparkle delta from an older build to <build>; pruned together with <build>.
        re.compile(rf"^{prefix}(?:arm64|x86_64|universal)-(?P<build>\d+)-\d+\.delta$"),
    ]
    # SSH daemon assets share the lifetime of the immutable app build. Keep
    # these patterns channel-independent so nightly and RC releases prune the
    # matching daemon binaries, checksums, and manifest together.
    patterns.extend([
        re.compile(r"^cmuxd-remote-(?:darwin|linux)-(?:arm64|amd64)-(?P<build>\d+)$"),
        re.compile(r"^cmuxd-remote-checksums-(?P<build>\d+)\.txt$"),
        re.compile(r"^cmuxd-remote-manifest-(?P<build>\d+)\.json$"),
        re.compile(r"^cmuxd-remote-THIRD_PARTY_LICENSES-(?P<build>\d+)\.txt$"),
        SOURCE_ARCHIVE_PATTERN,
    ])
    if name_prefix == DEFAULT_NAME_PREFIX:
        # Pre-variant nightly naming that still exists on the nightly release.
        patterns.append(re.compile(r"^cmux-nightly-universal-macos-(?P<build>\d+)\.dmg$"))
    return tuple(patterns)


def immutable_asset_patterns(name_prefix: str) -> list[re.Pattern[str]]:
    """Immutable asset names of one channel, e.g. cmux-nightly-macos- or cmux-rc-macos-."""
    return list(_immutable_asset_patterns_tuple(name_prefix))


@lru_cache(maxsize=32)
def _combined_build_regex(pattern_keys: tuple[tuple[str, int], ...]) -> re.Pattern[str] | None:
    if not pattern_keys:
        return None
    base_flags = pattern_keys[0][1]
    parts: list[str] = []
    for pat_str, flags in pattern_keys:
        if flags != base_flags or "(?P<build>" not in pat_str:
            return None
        parts.append(pat_str.replace("(?P<build>", "(", 1))
    try:
        return re.compile("|".join(parts), base_flags)
    except re.error:
        return None


def _resolve_combined_regex(patterns: list[re.Pattern[str]]) -> re.Pattern[str] | None:
    keys = tuple((p.pattern, p.flags) for p in patterns)
    if all(p.groups == 1 and "build" in p.groupindex for p in patterns):
        return _combined_build_regex(keys)
    return None


IMMUTABLE_ASSET_PATTERNS = immutable_asset_patterns(DEFAULT_NAME_PREFIX)


@dataclass(frozen=True)
class ReleaseAsset:
    asset_id: int
    name: str
    build: int


def log(message: str) -> None:
    print(message, flush=True)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Prune old immutable assets from the nightly GitHub release."
    )
    parser.add_argument("--repo", required=True, help="owner/repo, for example manaflow-ai/cmux")
    parser.add_argument("--release-tag", default="nightly", help="GitHub release tag to prune")
    parser.add_argument(
        "--name-prefix",
        default=DEFAULT_NAME_PREFIX,
        help="Immutable asset name prefix of the channel (cmux-nightly-macos- or cmux-rc-macos-)",
    )
    parser.add_argument(
        "--keep-builds",
        type=int,
        default=100,
        help="Number of newest immutable nightly builds to keep",
    )
    parser.add_argument(
        "--max-assets",
        type=int,
        default=950,
        help="Maximum total assets to leave before uploading the next build",
    )
    parser.add_argument(
        "--execute",
        action="store_true",
        help="Delete assets instead of printing a dry-run plan",
    )
    parser.add_argument(
        "--best-effort",
        action="store_true",
        help="Treat GitHub API rate limits as a skipped maintenance pass",
    )
    return parser.parse_args()


class GitHubAPIError(RuntimeError):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.message = message


def gh_json(*args: str) -> dict:
    proc = subprocess.run(
        ["gh", *args],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        stderr = (proc.stderr or proc.stdout).strip()
        raise subprocess.CalledProcessError(proc.returncode, proc.args, output=proc.stdout, stderr=stderr)
    if not proc.stdout:
        return {}
    return json.loads(proc.stdout)


def github_token() -> str | None:
    return os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")


def github_api_url(path: str) -> str:
    api_base = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
    return f"{api_base}/{path.lstrip('/')}"


def _retry_setting(name: str, default: float, *, integer: bool = False) -> float:
    raw = os.environ.get(name)
    if raw is None:
        return default
    try:
        value = int(raw) if integer else float(raw)
    except ValueError:
        return default
    return value if value >= 0 else default


def _retryable_api_error(status: int, message: str) -> bool:
    return status in {408, 425, 429} or status >= 500 or (
        status == 403 and "rate limit" in message.lower()
    )


# GH_APP_TOKEN (the release App, a separate actor) first when the job minted one; a refusal of it
# (401, 403, 429) switches to github.token for the rest of the run.
_app_token = [os.environ.get("GH_APP_TOKEN") or ""]


def github_api_json(method: str, path: str) -> dict:
    token = github_token()
    if token and _app_token[0] and _app_token[0] != token:
        try:
            return _github_api_json(method, path, _app_token[0], attempts=1)
        except GitHubAPIError as exc:
            if exc.status in (401, 403, 429):
                print(f"GitHub refused the release App token (HTTP {exc.status}); using github.token from here on",
                      file=sys.stderr, flush=True)
                _app_token[0] = ""
            elif exc.status and exc.status < 500:
                raise
            # A transport error or 5xx: this call goes through github.token's retries.
    return _github_api_json(method, path, token)


def _get_keepalive_conn(scheme: str, host: str, port: int | None) -> tuple[http.client.HTTPConnection, bool]:
    key = (scheme, host, port)
    cached_key = getattr(_HTTP_LOCAL, "key", None)
    conn = getattr(_HTTP_LOCAL, "conn", None)
    if conn is not None and cached_key == key:
        return conn, True
    if conn is not None:
        try:
            conn.close()
        except OSError:
            pass
    if scheme == "https":
        conn = http.client.HTTPSConnection(host, port=port, timeout=30)
    else:
        conn = http.client.HTTPConnection(host, port=port, timeout=30)
    _HTTP_LOCAL.key = key
    _HTTP_LOCAL.conn = conn
    return conn, False


def _reset_keepalive_conn() -> None:
    conn = getattr(_HTTP_LOCAL, "conn", None)
    if conn is not None:
        try:
            conn.close()
        except OSError:
            pass
    _HTTP_LOCAL.conn = None
    _HTTP_LOCAL.key = None


def _keepalive_request(
    method: str,
    url: str,
    headers: dict[str, str],
) -> tuple[int, str, str | None] | None:
    """Issue an HTTP/1.1 keep-alive request; returns (status, body, retry_after) or None to fall back."""
    parsed = urlsplit(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        return None
    req_path = parsed.path or "/"
    if parsed.query:
        req_path = f"{req_path}?{parsed.query}"
    req_headers = {**headers, "Connection": "keep-alive"}
    for retry_stale in (True, False):
        conn, reused = _get_keepalive_conn(parsed.scheme, parsed.hostname, parsed.port)
        try:
            conn.request(method, req_path, headers=req_headers)
            resp = conn.getresponse()
            raw = resp.read()
            status = resp.status
            retry_after = resp.getheader("Retry-After")
            if resp.will_close:
                _reset_keepalive_conn()
            if status in (301, 302, 303, 307, 308):
                return None
            return status, raw.decode("utf-8", errors="replace"), retry_after
        except (
            http.client.RemoteDisconnected,
            http.client.BadStatusLine,
            http.client.CannotSendRequest,
            http.client.ResponseNotReady,
            BrokenPipeError,
            ConnectionResetError,
        ):
            _reset_keepalive_conn()
            if reused and retry_stale:
                continue
            raise
        except (OSError, http.client.HTTPException):
            _reset_keepalive_conn()
            raise
    return None


def _github_api_json(method: str, path: str, token: str | None, *, attempts: int | None = None) -> dict:
    if token:
        url = github_api_url(path)
        headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "User-Agent": "cmux-nightly-prune",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        use_keepalive = (
            urllib.request.urlopen is _DEFAULT_URLOPEN
            and not any(os.environ.get(var) for var in _PROXY_ENV_VARS)
        )
        request = None if use_keepalive else urllib.request.Request(url, method=method, headers=headers)
        attempts = attempts or max(int(_retry_setting(
            "CMUX_NIGHTLY_GITHUB_API_MAX_ATTEMPTS", 4, integer=True
        )), 1)
        base_delay = _retry_setting("CMUX_NIGHTLY_GITHUB_API_RETRY_DELAY_SECONDS", 2.0)
        for attempt in range(attempts):
            try:
                if use_keepalive:
                    ka = _keepalive_request(method, url, headers)
                    if ka is not None:
                        status, body, retry_after = ka
                        if 200 <= status < 300:
                            if not body:
                                return {}
                            return json.loads(body)
                        if not _retryable_api_error(status, body) or attempt + 1 == attempts:
                            raise GitHubAPIError(status, body)
                        try:
                            delay = max(float(retry_after), 0.0) if retry_after else base_delay * (2 ** attempt)
                        except ValueError:
                            delay = base_delay * (2 ** attempt)
                        time.sleep(min(delay, 30.0))
                        continue
                    request = urllib.request.Request(url, method=method, headers=headers)
                # A stalled connection would otherwise block until the job ceiling.
                with urllib.request.urlopen(request, timeout=30) as response:
                    body = response.read().decode("utf-8")
                if not body:
                    return {}
                return json.loads(body)
            except urllib.error.HTTPError as exc:
                # A stalled or proxied failure can arrive without a body.
                message = (exc.fp.read() if exc.fp else b"").decode("utf-8", errors="replace")
                if not _retryable_api_error(exc.code, message) or attempt + 1 == attempts:
                    raise GitHubAPIError(exc.code, message) from exc
                retry_after = exc.headers.get("Retry-After") if exc.headers else None
                try:
                    delay = max(float(retry_after), 0.0) if retry_after else base_delay * (2 ** attempt)
                except ValueError:
                    delay = base_delay * (2 ** attempt)
            except (OSError, urllib.error.URLError, http.client.HTTPException) as exc:
                if attempt + 1 == attempts:
                    raise GitHubAPIError(0, str(exc)) from exc
                delay = base_delay * (2 ** attempt)
            time.sleep(min(delay, 30.0))

    if shutil.which("gh"):
        args = ["api"]
        if method != "GET":
            args.extend(["-X", method])
        args.append(path)
        return gh_json(*args)

    raise RuntimeError("Set GH_TOKEN or install gh to access the GitHub API")


def load_release(repo: str, release_tag: str) -> dict | None:
    try:
        return github_api_json("GET", f"repos/{repo}/releases/tags/{release_tag}")
    except GitHubAPIError as exc:
        if exc.status == 404 or "not found" in exc.message.lower():
            return None
        raise
    except subprocess.CalledProcessError as exc:
        message = (exc.stderr or exc.output or "").lower()
        if "404" in message or "not found" in message:
            return None
        raise


def extract_build(name: str, patterns: list[re.Pattern[str]] = IMMUTABLE_ASSET_PATTERNS) -> int | None:
    combined = _resolve_combined_regex(patterns)
    if combined is not None:
        match = combined.match(name)
        if match is None:
            return None
        return int(match.group(match.lastindex))
    for pattern in patterns:
        match = pattern.match(name)
        if match:
            return int(match.group("build"))
    return None


def collect_immutable_assets(
    release: dict, patterns: list[re.Pattern[str]] = IMMUTABLE_ASSET_PATTERNS
) -> tuple[list[ReleaseAsset], int]:
    immutable_assets: list[ReleaseAsset] = []
    ignored_assets = 0
    combined = _resolve_combined_regex(patterns)
    if combined is not None:
        match_fn = combined.match
        for asset in release.get("assets", []):
            name = asset["name"]
            match = match_fn(name)
            if match is None:
                ignored_assets += 1
                continue
            immutable_assets.append(
                ReleaseAsset(
                    asset_id=asset["id"],
                    name=name,
                    build=int(match.group(match.lastindex)),
                )
            )
        return immutable_assets, ignored_assets

    for asset in release.get("assets", []):
        name = asset["name"]
        build = extract_build(name, patterns)
        if build is None:
            ignored_assets += 1
            continue
        immutable_assets.append(
            ReleaseAsset(
                asset_id=asset["id"],
                name=name,
                build=build,
            )
        )
    return immutable_assets, ignored_assets


def deletion_order(asset: ReleaseAsset) -> tuple[bool, str]:
    """Within one build the source archive goes last, so an interrupted pass
    leaves an archive with no app, never an app with no archive."""
    return (is_source_archive(asset.name), asset.name)


def check_source_archive_retention(
    assets: list[ReleaseAsset], to_delete: list[ReleaseAsset]
) -> None:
    """Refuse a plan that deletes a source archive while an app asset that
    names it (any other asset of its build) stays on the release."""
    deleted_archives = [asset for asset in to_delete if is_source_archive(asset.name)]
    if not deleted_archives:
        return
    deleted = {asset.asset_id for asset in to_delete}
    archive_builds = {archive.build for archive in deleted_archives}
    kept_by_build: dict[int, list[str]] = defaultdict(list)
    for asset in assets:
        if asset.build in archive_builds and asset.asset_id not in deleted:
            kept_by_build[asset.build].append(asset.name)
    for archive in deleted_archives:
        kept = kept_by_build.get(archive.build)
        if kept:
            raise RuntimeError(
                f"refusing to delete {archive.name}: build {archive.build} still has "
                f"{', '.join(sorted(kept))}, whose source offer names it"
            )


# The newest builds no rule deletes: the newest and the one a feed rollback serves
# (nightly-next-rollback.yml checks that the build it falls back to is downloadable).
ROLLBACK_FLOOR = 2


def partition_assets(
    assets: list[ReleaseAsset], keep_builds: int, total_assets: int, max_assets: int
) -> tuple[list[ReleaseAsset], list[int]]:
    assets_by_build: dict[int, list[ReleaseAsset]] = defaultdict(list)
    for asset in assets:
        assets_by_build[asset.build].append(asset)

    ordered_builds = sorted(assets_by_build, reverse=True)
    to_delete: list[ReleaseAsset] = []
    for build in ordered_builds[keep_builds:]:
        to_delete.extend(sorted(assets_by_build[build], key=deletion_order))

    assets_after_prune = total_assets - len(to_delete)
    for build in reversed(ordered_builds[ROLLBACK_FLOOR:keep_builds]):
        if assets_after_prune <= max_assets:
            break
        build_assets = sorted(assets_by_build[build], key=deletion_order)
        to_delete.extend(build_assets)
        assets_after_prune -= len(build_assets)

    if assets_after_prune > max_assets:
        raise RuntimeError(
            f"Cannot reduce release from {total_assets} to {max_assets} assets "
            f"without deleting the newest {ROLLBACK_FLOOR} immutable builds"
        )

    check_source_archive_retention(assets, to_delete)
    return to_delete, ordered_builds


def delete_assets(repo: str, assets: list[ReleaseAsset]) -> None:
    total = len(assets)
    for index, asset in enumerate(assets, start=1):
        log(f"[{index}/{total}] deleting {asset.name}")
        try:
            github_api_json("DELETE", f"repos/{repo}/releases/assets/{asset.asset_id}")
        except GitHubAPIError as error:
            # Another retry or maintenance pass may have completed the delete.
            if error.status != 404:
                raise
            log(f"{asset.name} was already deleted; continuing")


def is_rate_limit_error(error: GitHubAPIError | subprocess.CalledProcessError) -> bool:
    if isinstance(error, GitHubAPIError):
        return error.status in {403, 429} and "rate limit" in error.message.lower()
    message = str(error.stderr or error.output or "").lower()
    return "rate limit" in message


def main() -> int:
    args = parse_args()
    if args.keep_builds < ROLLBACK_FLOOR:
        print(f"--keep-builds must be at least {ROLLBACK_FLOOR} (the newest build and the one a rollback serves)",
              file=sys.stderr)
        return 2
    if args.max_assets < 1:
        print("--max-assets must be at least 1", file=sys.stderr)
        return 2

    try:
        release = load_release(args.repo, args.release_tag)
    except (GitHubAPIError, subprocess.CalledProcessError) as error:
        if args.best_effort and is_rate_limit_error(error):
            log(f"GitHub API rate limit reached; skipping {args.release_tag!r} prune pass.")
            return 0
        raise
    if release is None:
        log(f"Release {args.release_tag!r} does not exist yet, nothing to prune.")
        return 0

    immutable_assets, ignored_assets = collect_immutable_assets(
        release, immutable_asset_patterns(args.name_prefix)
    )
    total_assets = len(release.get("assets", []))
    to_delete, ordered_builds = partition_assets(
        immutable_assets, args.keep_builds, total_assets, args.max_assets
    )

    kept_builds = min(args.keep_builds, len(ordered_builds))
    log(
        f"Release {args.release_tag!r} has {total_assets} assets total, "
        f"{len(immutable_assets)} immutable assets across {len(ordered_builds)} builds, "
        f"and {ignored_assets} non-immutable alias assets."
    )
    log(
        f"Keeping the newest {kept_builds} builds where possible, limiting the release to "
        f"{args.max_assets} assets, and keeping "
        f"{len(immutable_assets) - len(to_delete)} immutable assets."
    )

    if not to_delete:
        log("Nothing to prune.")
        return 0

    oldest_deleted = min(asset.build for asset in to_delete)
    newest_deleted = max(asset.build for asset in to_delete)
    log(
        f"{'Deleting' if args.execute else 'Would delete'} {len(to_delete)} immutable assets "
        f"from builds {oldest_deleted} through {newest_deleted}."
    )

    preview = to_delete[:20]
    for asset in preview:
        log(f"  {asset.name}")
    if len(to_delete) > len(preview):
        log(f"  ... and {len(to_delete) - len(preview)} more")

    if not args.execute:
        log("Dry run only. Re-run with --execute to delete assets.")
        return 0

    try:
        delete_assets(args.repo, to_delete)
    except (GitHubAPIError, subprocess.CalledProcessError) as error:
        if args.best_effort and is_rate_limit_error(error):
            log(f"GitHub API rate limit reached during deletion; prune pass is incomplete.")
            return 0
        raise
    log("Prune complete.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
