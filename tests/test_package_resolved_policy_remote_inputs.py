#!/usr/bin/env python3
"""Behavioral tests for SwiftPM remote-input closure comparisons."""

from __future__ import annotations

import importlib.util
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "check-package-resolved-policy.py"
SPEC = importlib.util.spec_from_file_location("package_resolved_policy", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
POLICY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(POLICY)


def test_duplicate_path_to_existing_remote_input_is_unchanged() -> None:
    remote_call = '.package(url: "https://example.com/remote.git", from: "1.0.0")'
    previous = {
        "root": POLICY.PackageNode(False, ["path-a"], frozenset()),
        "path-a": POLICY.PackageNode(False, ["remote-owner"], frozenset()),
        "remote-owner": POLICY.PackageNode(True, [], frozenset({remote_call})),
    }
    current = {
        **previous,
        "root": POLICY.PackageNode(False, ["path-a", "path-b"], frozenset()),
        "path-b": POLICY.PackageNode(False, ["remote-owner"], frozenset()),
    }

    assert POLICY.closure_remote_dependency_calls("root", previous) == frozenset(
        {remote_call}
    )
    assert POLICY.closure_remote_dependency_calls("root", current) == (
        POLICY.closure_remote_dependency_calls("root", previous)
    )


def test_new_remote_input_changes_the_closure() -> None:
    remote_call = '.package(url: "https://example.com/new.git", from: "1.0.0")'
    previous = {"root": POLICY.PackageNode(False, [], frozenset())}
    current = {
        "root": POLICY.PackageNode(False, ["path-b"], frozenset()),
        "path-b": POLICY.PackageNode(True, [], frozenset({remote_call})),
    }

    assert POLICY.closure_remote_dependency_calls("root", previous) == frozenset()
    assert POLICY.closure_remote_dependency_calls("root", current) == frozenset(
        {remote_call}
    )


CRYPTO = '.package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2")'
ASN1 = '.package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.3")'
COLLECTIONS = '.package(url: "https://github.com/apple/swift-collections.git", from: "1.1.0")'


def test_split_manifest_by_host_separates_linux_only_branches() -> None:
    darwin, linux = POLICY.split_manifest_by_host(
        "\n".join(
            [
                "var deps: [Package.Dependency] = []",
                "#if os(Linux) // swift-crypto stands in for CryptoKit",
                f"deps.append({CRYPTO})",
                "#if DEBUG",
                f"deps.append({ASN1})",
                "#endif",
                "#else",
                f"deps.append({COLLECTIONS})",
                "#endif",
                "#if !os(Linux)",
                "darwinOnly()",
                "#else",
                "linuxOnly()",
                "#endif",
                "#if os(Linux)",
                "linuxBranch()",
                "#elseif os(Windows)",
                "elseifBranch()",
                "#endif",
                "#if canImport(Darwin)",
                "otherCondition()",
                "#endif",
                "",
            ]
        )
    )

    assert CRYPTO in linux and ASN1 in linux and "linuxOnly()" in linux
    assert "linuxBranch()" in linux
    assert CRYPTO not in darwin and ASN1 not in darwin
    assert COLLECTIONS in darwin and "darwinOnly()" in darwin
    # Unrecognised branches stay Darwin-visible, so the policy only gets stricter.
    assert "elseifBranch()" in darwin and "otherCondition()" in darwin
    assert "#if" not in darwin and "#if" not in linux


def test_unbalanced_conditionals_are_all_darwin_visible() -> None:
    text = "\n".join(
        [
            "/*",
            "#if os(Linux)",
            "*/",
            "let deps: [Package.Dependency] = [",
            f"    {COLLECTIONS},",
            "]",
            "",
        ]
    )

    darwin, linux = POLICY.split_manifest_by_host(text)

    assert COLLECTIONS in darwin
    assert linux == ""


def test_package_graph_keeps_linux_only_calls_out_of_darwin_inputs(tmp_path: Path) -> None:
    manifest = tmp_path / "Crypto" / "Package.swift"
    manifest.parent.mkdir()
    manifest.write_text(
        "var deps: [Package.Dependency] = []\n"
        "#if os(Linux)\n"
        f"deps += [{CRYPTO}, {ASN1}]\n"
        "#endif\n"
        "let package = Package(name: \"Crypto\", dependencies: deps)\n",
        encoding="utf-8",
    )

    node = POLICY.package_graph({"Crypto": manifest})["Crypto"]

    assert node.has_url_dependency is False
    assert node.url_calls == frozenset()
    assert node.linux_url_calls == frozenset({CRYPTO[len(".package("):-1], ASN1[len(".package("):-1]})
    assert POLICY.package_roots_requiring_lockfiles({"Crypto": manifest}, {"Crypto": node}) == set()


def linux_node(*calls: str) -> object:
    return POLICY.PackageNode(
        False, [], frozenset(), frozenset(call[len(".package("):-1] for call in calls)
    )


def test_linux_only_pins_must_be_exact_and_agree() -> None:
    manifests = {name: Path(name) / "Package.swift" for name in ("a", "b", "c")}

    assert POLICY.linux_only_pin_errors(
        manifests, {"a": linux_node(CRYPTO, ASN1), "b": linux_node(CRYPTO)}
    ) == []

    ranged = '.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0")'
    errors = POLICY.linux_only_pin_errors(manifests, {"a": linux_node(ranged)})
    assert len(errors) == 1 and "must be pinned with `exact:" in errors[0]

    other = '.package(url: "https://github.com/apple/swift-crypto", exact: "4.5.1")'
    errors = POLICY.linux_only_pin_errors(
        manifests, {"a": linux_node(CRYPTO), "b": linux_node(CRYPTO), "c": linux_node(other)}
    )
    assert len(errors) == 1 and "disagree" in errors[0] and "4.5.1 in c/Package.swift" in errors[0]


def main() -> int:
    import tempfile

    test_duplicate_path_to_existing_remote_input_is_unchanged()
    test_new_remote_input_changes_the_closure()
    test_split_manifest_by_host_separates_linux_only_branches()
    test_unbalanced_conditionals_are_all_darwin_visible()
    with tempfile.TemporaryDirectory() as tmp:
        test_package_graph_keeps_linux_only_calls_out_of_darwin_inputs(Path(tmp))
    test_linux_only_pins_must_be_exact_and_agree()
    print("PASS: SwiftPM policy compares effective remote inputs")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
