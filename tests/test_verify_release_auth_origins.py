import importlib.util
import plistlib
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/verify-release-auth-origins.py"
SPEC = importlib.util.spec_from_file_location("verify_release_auth_origins", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(MODULE)


def write_app(tmp_path, values):
    plist = tmp_path / "cmux.app" / "Contents" / "Info.plist"
    plist.parent.mkdir(parents=True)
    plist.write_bytes(plistlib.dumps(values))
    return plist.parent.parent


def test_empty_release_metadata_is_safe(tmp_path):
    assert MODULE.verify(write_app(tmp_path, {"CFBundleIdentifier": "com.cmuxterm.app"})) == []


def test_production_origins_are_allowed(tmp_path):
    assert MODULE.verify(
        write_app(
            tmp_path,
            {"LSEnvironment": {"CMUX_API_BASE_URL": "https://cmux.com"}},
        )
    ) == []


def test_staging_and_local_origins_are_rejected(tmp_path):
    errors = MODULE.verify(
        write_app(
            tmp_path,
            {
                "LSEnvironment": {
                    "CMUX_AUTH_WWW_ORIGIN": "https://cmux-staging.vercel.app",
                    "CMUX_API_BASE_URL": "http://localhost:3777",
                }
            },
        )
    )
    assert len(errors) == 3


def test_non_auth_metadata_does_not_allow_staging_url(tmp_path):
    errors = MODULE.verify(write_app(tmp_path, {"CMUXNotes": "https://cmux-staging.vercel.app"}))
    assert errors and "non-production auth origin" in errors[0]
