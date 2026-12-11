#!/usr/bin/env python3
"""Windows desktop browser GA security parity gate (CMUX-2540).

Enforces Chrome security parity requirements before any Windows desktop browser
or CEF payload can ship to Windows GA:

1. App-Bound Encryption (ABE): any Windows MSI or CEF manifest carrying non-
   daemon binaries (anything outside the strict daemon-only allowlist) or any
   Windows CEF pin must ship and declare a dedicated, Authenticode-signed
   elevation service `.exe` with a valid non-nil COM CLSID (distinct from
   Chrome's own CLSID) and `app_bound_encryption.enabled = true`. Raw
   DPAPI-only cookie encryption is refused for Windows browser GA.
2. Windows TPM DBSC: Windows browser GA must positively record
   `enable_bound_session_credentials = true` and `verified_on_windows_tpm = true`
   with a concrete non-placeholder `evidence_ref`.
3. Chromium GN security flags: any Windows CEF manifest entry must record
   `dcheck_always_on = false`, `v8_enable_sandbox = true`,
   `enable_bound_session_credentials = true`, and `safe_browsing_mode` in {1, 2}.
4. Pairing key storage (`cmux-tui/crates/cmux-server/src/pairing/protect.rs`):
   Windows key sealing/opening must stay DPAPI/TPM-backed with
   `CRYPTPROTECT_UI_FORBIDDEN`, zeroize decrypted DPAPI buffers before
   `LocalFree`, forbid `CRYPTPROTECT_LOCAL_MACHINE`, and never accept the POSIX
   plaintext protection kind on Windows.

Daemon-only Windows MSIs (strictly matching the 5 daemon binaries in
`scripts/ci/windows-msi.py`) pass normal verification; passing
`--require-browser-ga` enforces full ABE + TPM DBSC readiness unconditionally.
"""
import argparse
import json
import re
import sys
from pathlib import Path

DAEMON_ONLY_FILES = frozenset(
    {
        "cmux.exe",
        "cmux-tui-hook.exe",
        "cmux-tui-host.exe",
        "cmux-relay.exe",
        "chatmux-relay.exe",
    }
)

WINDOWS_TARGET_RE = re.compile(
    r"(?:^|[^a-z0-9])(windows|win32|win64|pc-windows|windows-gnu|windows-msvc)(?:$|[^a-z0-9])",
    re.IGNORECASE,
)

# Balanced optional braces around a standard RFC 4122 GUID.
GUID_RE = re.compile(
    r"^(?:\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}|"
    r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$"
)

NIL_GUID = "00000000-0000-0000-0000-000000000000"
# Chrome Stable's own ElevationService CLSID; cmux must register its own COM CLSID.
CHROME_ELEVATION_CLSID = "708860e0-f641-4611-8895-7d867dd3675b"

ELEVATION_EXE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\.exe$")

PLACEHOLDER_EVIDENCE = frozenset({"tbd", "todo", "none", "n/a", "na", "placeholder", "pending", "fixme"})


def _is_true(value):
    return value is True


def _is_positive_int(value):
    return type(value) is int and value > 0


def _is_valid_safe_browsing_mode(value):
    if isinstance(value, bool):
        return False
    if isinstance(value, int):
        return value in (1, 2)
    if isinstance(value, str):
        return value.strip() in ("1", "2")
    return False


def _validate_msi_files(files_map):
    """Returns (errors, has_non_daemon_payload)."""
    if not isinstance(files_map, dict) or not files_map:
        return ["Windows MSI manifest `files` must be a non-empty JSON object mapping filenames to positive sizes"], True
    errors = []
    has_non_daemon = False
    for name, size in files_map.items():
        if not isinstance(name, str) or not name.strip():
            errors.append("Windows MSI manifest `files` contains an empty filename")
            has_non_daemon = True
            continue
        if not _is_positive_int(size):
            errors.append(f"Windows MSI manifest `files[{name!r}]` must be a positive integer byte size")
        if name.strip().lower() not in DAEMON_ONLY_FILES:
            has_non_daemon = True
    return errors, has_non_daemon


def _check_abe(abe, packaged_files=None):
    errors = []
    if not isinstance(abe, dict):
        return ["Windows browser GA requires App-Bound Encryption (`app_bound_encryption` block missing)"]
    if not _is_true(abe.get("enabled")):
        errors.append("App-Bound Encryption must be positively enabled (`app_bound_encryption.enabled = true`)")
    binary = abe.get("elevation_service_binary")
    if not isinstance(binary, str) or not ELEVATION_EXE_RE.fullmatch(binary.strip()):
        errors.append(
            "App-Bound Encryption requires a dedicated elevation service `.exe` filename (`elevation_service_binary`)"
        )
    else:
        clean_bin = binary.strip().lower()
        if clean_bin in DAEMON_ONLY_FILES or "browser" in clean_bin:
            errors.append(
                f"App-Bound Encryption elevation service `{binary}` must be a dedicated service binary, not a daemon or browser executable"
            )
        elif packaged_files is not None:
            packaged_map = {str(k).strip().lower(): v for k, v in packaged_files.items()}
            if clean_bin not in packaged_map:
                errors.append(
                    f"App-Bound Encryption elevation service `{binary}` is not present in packaged MSI `files`"
                )
            elif not _is_positive_int(packaged_map[clean_bin]):
                errors.append(
                    f"App-Bound Encryption elevation service `{binary}` must have a positive byte size in MSI `files`"
                )

    clsid = abe.get("elevation_service_clsid")
    if not isinstance(clsid, str) or not GUID_RE.fullmatch(clsid.strip()):
        errors.append("App-Bound Encryption requires a valid COM CLSID GUID (`elevation_service_clsid`)")
    else:
        normalized = clsid.strip().strip("{}").lower()
        if normalized == NIL_GUID:
            errors.append("App-Bound Encryption `elevation_service_clsid` must not be the nil GUID")
        elif normalized == CHROME_ELEVATION_CLSID:
            errors.append(
                "App-Bound Encryption `elevation_service_clsid` must use a cmux-specific CLSID, not Chrome's CLSID"
            )

    if not _is_true(abe.get("authenticode_signed")):
        errors.append(
            "App-Bound Encryption elevation service must be Authenticode-signed (`authenticode_signed = true`)"
        )
    return errors


def _check_tpm_dbsc(dbsc):
    errors = []
    if not isinstance(dbsc, dict):
        return ["Windows browser GA requires Windows TPM DBSC verification (`tpm_dbsc` block missing)"]
    if not _is_true(dbsc.get("enabled")):
        errors.append("Windows TPM DBSC must be enabled (`tpm_dbsc.enabled = true`)")
    if not _is_true(dbsc.get("enable_bound_session_credentials")):
        errors.append("Windows TPM DBSC requires `enable_bound_session_credentials = true`")
    if not _is_true(dbsc.get("verified_on_windows_tpm")):
        errors.append(
            "Windows TPM DBSC must be verified on real Windows TPM hardware (`verified_on_windows_tpm = true`)"
        )
    evidence = dbsc.get("evidence_ref")
    if not isinstance(evidence, str) or not evidence.strip() or evidence.strip().lower() in PLACEHOLDER_EVIDENCE:
        errors.append("Windows TPM DBSC requires a concrete non-placeholder `evidence_ref`")
    return errors


def check_msi_manifest(manifest, require_browser_ga=False):
    if not isinstance(manifest, dict):
        return ["Windows MSI manifest must be a JSON object"]
    files = manifest.get("files")
    file_errors, has_non_daemon = _validate_msi_files(files)
    if not has_non_daemon and not require_browser_ga:
        return file_errors

    errors = list(file_errors)
    sec = manifest.get("windows_browser_security")
    if not isinstance(sec, dict):
        errors.append(
            "Windows browser GA MSI requires `windows_browser_security` with App-Bound Encryption and TPM DBSC"
        )
        return errors

    if not _is_true(manifest.get("signed")) or manifest.get("signer") != "release":
        errors.append(
            "Windows browser GA MSI must be Authenticode release-signed (`signed = true` and `signer = \"release\"`)"
        )
    errors.extend(
        _check_abe(sec.get("app_bound_encryption"), packaged_files=files if isinstance(files, dict) else {})
    )
    errors.extend(_check_tpm_dbsc(sec.get("tpm_dbsc")))
    return errors


def _is_windows_entry(key_name, obj):
    if key_name and WINDOWS_TARGET_RE.search(str(key_name)):
        return True
    if not isinstance(obj, dict):
        return False
    for field in ("platform", "os", "target", "arch", "asset", "url", "r2_key", "debug_asset", "debug_r2_key"):
        val = obj.get(field)
        if isinstance(val, str) and WINDOWS_TARGET_RE.search(val):
            return True
    return False


def _collect_windows_cef_entries(node, path="$"):
    found = []
    if not isinstance(node, dict):
        return found
    if path == "$" and _is_windows_entry(None, node):
        found.append((path, node))
    for k, v in node.items():
        child_path = f"{path}.{k}"
        if isinstance(v, dict):
            if _is_windows_entry(k, v):
                found.append((child_path, v))
            else:
                found.extend(_collect_windows_cef_entries(v, child_path))
        elif WINDOWS_TARGET_RE.search(str(k)):
            found.append((child_path, v))
    return found


def check_cef_manifest(manifest):
    if not isinstance(manifest, dict):
        return ["CEF manifest must be a JSON object"]
    win_entries = _collect_windows_cef_entries(manifest)
    if not win_entries:
        return []

    errors = []
    for entry_path, win in win_entries:
        if not isinstance(win, dict):
            errors.append(f"Windows CEF manifest entry `{entry_path}` must be a JSON object")
            continue
        gn = win.get("gn_args")
        if not isinstance(gn, dict):
            errors.append(f"Windows CEF manifest entry `{entry_path}` must record `gn_args`")
        else:
            if gn.get("dcheck_always_on") is not False:
                errors.append(f"Windows CEF `{entry_path}.gn_args.dcheck_always_on` must be false")
            if gn.get("v8_enable_sandbox") is not True:
                errors.append(f"Windows CEF `{entry_path}.gn_args.v8_enable_sandbox` must be true")
            if gn.get("enable_bound_session_credentials") is not True:
                errors.append(f"Windows CEF `{entry_path}.gn_args.enable_bound_session_credentials` must be true")
            if not _is_valid_safe_browsing_mode(gn.get("safe_browsing_mode")):
                errors.append(f"Windows CEF `{entry_path}.gn_args.safe_browsing_mode` must be 1 or 2")

        errors.extend(_check_abe(win.get("app_bound_encryption"), packaged_files=None))
        errors.extend(_check_tpm_dbsc(win.get("tpm_dbsc")))
    return errors


def _strip_rust_comments(source):
    out = []
    i = 0
    n = len(source)
    in_str = False
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
        elif ch == "/" and nxt == "/":
            i += 2
            while i < n and source[i] != "\n":
                i += 1
        elif ch == "/" and nxt == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if source[i : i + 2] == "/*":
                    depth += 1
                    i += 2
                elif source[i : i + 2] == "*/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def _extract_rust_fn_body(code, fn_name):
    m = re.search(rf"\bfn\s+{re.escape(fn_name)}\b[^{{]*\{{", code)
    if not m:
        return None
    start = m.end() - 1
    depth = 0
    for idx in range(start, len(code)):
        if code[idx] == "{":
            depth += 1
        elif code[idx] == "}":
            depth -= 1
            if depth == 0:
                return code[start + 1 : idx]
    return None


def _extract_call_args(code, fn_name):
    m = re.search(rf"\b{re.escape(fn_name)}\s*\(", code)
    if not m:
        return None
    start = m.end() - 1
    depth = 0
    for idx in range(start, len(code)):
        if code[idx] == "(":
            depth += 1
        elif code[idx] == ")":
            depth -= 1
            if depth == 0:
                return code[start + 1 : idx]
    return None


def check_protect_source(source):
    code = _strip_rust_comments(source)
    errors = []

    if not re.search(r'#\[cfg\(windows\)\]\s*const\s+DPAPI\s*:\s*&str\s*=\s*"windows-dpapi-user-v1"\s*;', code):
        errors.append("protect.rs must declare `#[cfg(windows)] const DPAPI: &str = \"windows-dpapi-user-v1\";`")
    if not re.search(r'#\[cfg\(not\(windows\)\)\]\s*const\s+POSIX\s*:\s*&str\s*=\s*"posix-private-file-v1"\s*;', code):
        errors.append("protect.rs must gate `POSIX` behind `#[cfg(not(windows))]`")
    if "CRYPTPROTECT_LOCAL_MACHINE" in code:
        errors.append("protect.rs must not use machine-wide DPAPI (`CRYPTPROTECT_LOCAL_MACHINE`)")
    if not re.search(r"\bconst\s+CRYPTPROTECT_UI_FORBIDDEN\s*:\s*u32\s*=\s*(?:0x0*1|1)\s*;", code):
        errors.append("protect.rs must define `const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x1;`")

    supported_body = _extract_rust_fn_body(code, "supported")
    if supported_body is None or not re.search(
        r"#\[cfg\(windows\)\]\s*\{\s*protection\s*==\s*DPAPI\s*\}", supported_body
    ):
        errors.append("protect.rs `supported()` must strictly accept only `DPAPI` under `#[cfg(windows)]`")

    seal_body = _extract_rust_fn_body(code, "seal")
    if seal_body is None or not re.search(
        r"#\[cfg\(windows\)\]\s*\{\s*Ok\(\(DPAPI,\s*windows::crypt\(bytes,\s*true\)\?\)\)\s*\}",
        seal_body,
    ):
        errors.append("protect.rs `seal()` must seal via `windows::crypt(bytes, true)` under `#[cfg(windows)]`")

    open_body = _extract_rust_fn_body(code, "open")
    if open_body is None:
        errors.append("protect.rs is missing `open()`")
    else:
        if not re.search(
            r"#\[cfg\(windows\)\]\s*if\s+protection\s*==\s*DPAPI\s*\{\s*return\s+windows::crypt\(bytes,\s*false\)\s*;\s*\}",
            open_body,
        ):
            errors.append("protect.rs `open()` must only unseal `DPAPI` via `windows::crypt(bytes, false)` on Windows")
        if not re.search(
            r"#\[cfg\(not\(windows\)\)\]\s*if\s+protection\s*==\s*POSIX\s*\{\s*return\s+Ok\(bytes\.to_vec\(\)\)\s*;\s*\}",
            open_body,
        ):
            errors.append("protect.rs `open()` must gate `POSIX` plaintext pass-through strictly behind `#[cfg(not(windows))]`")

    crypt_body = _extract_rust_fn_body(code, "crypt")
    if crypt_body is None:
        errors.append("protect.rs is missing `windows::crypt()`")
    else:
        for api in ("CryptProtectData", "CryptUnprotectData"):
            call_args = _extract_call_args(crypt_body, api)
            if call_args is None or not re.search(r"\bCRYPTPROTECT_UI_FORBIDDEN\b", call_args):
                errors.append(f"protect.rs `windows::crypt()` must call `{api}` with `CRYPTPROTECT_UI_FORBIDDEN`")
        if not re.search(r"\bzeroize::Zeroize::zeroize\s*\(", code):
            errors.append("protect.rs must call `zeroize::Zeroize::zeroize(...)` on decrypted DPAPI output buffers before `LocalFree`")

    return errors


def run_checks(repo_root, msi_manifest_path=None, cef_manifest_path=None, require_browser_ga=False):
    root = Path(repo_root)
    errors = []

    protect_path = root / "cmux-tui" / "crates" / "cmux-server" / "src" / "pairing" / "protect.rs"
    if not protect_path.is_file():
        errors.append(f"missing Windows key protection source: {protect_path}")
    else:
        try:
            protect_src = protect_path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as exc:
            errors.append(f"failed to read {protect_path}: {exc}")
        else:
            errors.extend(check_protect_source(protect_src))

    cef_path = Path(cef_manifest_path) if cef_manifest_path else root / "scripts" / "cmux-next" / "cef-manifest.json"
    if not cef_path.is_file():
        errors.append(f"missing CEF manifest: {cef_path}")
    else:
        try:
            cef_data = json.loads(cef_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, ValueError) as exc:
            errors.append(f"failed to parse {cef_path}: {exc}")
        else:
            errors.extend(check_cef_manifest(cef_data))

    if msi_manifest_path:
        p = Path(msi_manifest_path)
        if not p.is_file():
            errors.append(f"missing Windows MSI manifest: {p}")
        else:
            try:
                msi_data = json.loads(p.read_text(encoding="utf-8"))
            except (OSError, UnicodeDecodeError, ValueError) as exc:
                errors.append(f"failed to parse {p}: {exc}")
            else:
                errors.extend(check_msi_manifest(msi_data, require_browser_ga=require_browser_ga))
    elif require_browser_ga:
        errors.append("--require-browser-ga requires --msi-manifest proving App-Bound Encryption and TPM DBSC")

    return errors


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        default=str(Path(__file__).resolve().parents[2]),
        help="Repository root path",
    )
    parser.add_argument("--msi-manifest", help="Path to a built Windows MSI `.msi.json` manifest")
    parser.add_argument("--cef-manifest", help="Override path to `cef-manifest.json`")
    parser.add_argument(
        "--require-browser-ga",
        action="store_true",
        help="Fail unless full Windows browser GA ABE + TPM DBSC parity is present",
    )
    args = parser.parse_args(argv)
    errors = run_checks(
        args.repo_root,
        msi_manifest_path=args.msi_manifest,
        cef_manifest_path=args.cef_manifest,
        require_browser_ga=args.require_browser_ga,
    )
    if errors:
        for err in errors:
            print(f"windows-security-parity: {err}", file=sys.stderr)
        return 1
    print("windows-security-parity: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
