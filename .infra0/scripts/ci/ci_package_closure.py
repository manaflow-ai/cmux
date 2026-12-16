#!/usr/bin/env python3
"""The local Swift packages the cmux-next app target links, read from cmux.xcodeproj and each
Package.swift, for detect_ci_change_areas.py's macOS routing.

Split out of detect_ci_change_areas.py, which re-exports every name here, to keep that router under its
tests/test_ci_routers_ratchet.py budget."""

from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Optional
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # siblings, under `python3 -I` too
from ci_source_refs import _git_env  # noqa: E402


MACOS_XCODE_PROJECT_PATH = "cmux.xcodeproj/project.pbxproj"
MACOS_PRODUCT_TARGET = "cmux-next"
_LOCAL_PATH_DEPENDENCY_RE = re.compile(r'\.package\(\s*(?:name:\s*"[^"]*"\s*,\s*)?path:\s*"([^"]+)"')
_LOCAL_PATH_DECLARATION_RE = re.compile(r"\.package\([^)]*\bpath\s*:", re.DOTALL)
_PACKAGE_PRODUCT_RE = re.compile(r'\.(?:library|executable|plugin)\s*\(\s*name:\s*"([^"]+)"', re.DOTALL)
_PBX_OBJECT_RE = re.compile(r"(?m)^[ \t]*([A-Za-z0-9]+)\s+/\*[^*]*\*/\s*=\s*\{([\s\S]*?)\};[ \t]*$")


def _pbx_section(project: str, name: str) -> str:
    begin = f"/* Begin {name} section */"
    end = f"/* End {name} section */"
    if project.count(begin) != 1 or project.count(end) != 1:
        raise ValueError(f"expected one {name} section")
    start = project.index(begin) + len(begin)
    finish = project.index(end, start)
    return project[start:finish]


def _pbx_objects(section: str) -> dict[str, str]:
    objects: dict[str, str] = {}
    for match in _PBX_OBJECT_RE.finditer(section):
        identifier, body = match.groups()
        if identifier in objects:
            raise ValueError(f"duplicate pbx object {identifier}")
        objects[identifier] = body
    if not objects:
        raise ValueError("pbx section contained no readable objects")
    return objects


def _pbx_field(body: str, field: str, *, required: bool = True) -> Optional[str]:
    matches = re.findall(rf"(?:^|;)\s*{re.escape(field)}\s*=\s*([^;]+);", body, flags=re.MULTILINE)
    if len(matches) > 1:
        raise ValueError(f"duplicate pbx field {field}")
    if not matches:
        if required:
            raise ValueError(f"missing pbx field {field}")
        return None
    value = matches[0].strip()
    if len(value) >= 2 and value[0] == value[-1] == '"':
        value = value[1:-1]
    return value


def _pbx_reference_id(value: str) -> str:
    match = re.fullmatch(r"([A-Za-z0-9]+)(?:\s+/\*[^*]*\*/)?", value.strip())
    if match is None:
        raise ValueError(f"unreadable pbx reference {value!r}")
    return match.group(1)


def _pbx_list_ids(body: str, field: str, *, required: bool = False) -> list[str]:
    matches = re.findall(rf"(?:^|;)\s*{re.escape(field)}\s*=\s*\(([\s\S]*?)\);", body, flags=re.MULTILINE)
    if len(matches) > 1:
        raise ValueError(f"duplicate pbx list {field}")
    if not matches:
        if required:
            raise ValueError(f"missing pbx list {field}")
        if re.search(rf"(?:^|;)\s*{re.escape(field)}\s*=", body, flags=re.MULTILINE):
            raise ValueError(f"unreadable pbx list {field}")
        return []
    identifiers: list[str] = []
    for entry in matches[0].split(","):
        if not entry.strip():
            continue
        identifiers.append(_pbx_reference_id(entry))
    return identifiers


def _gitlink(root: Path, directory: str) -> bool:
    try:
        output = subprocess.check_output(
            ["git", "-C", str(root), "ls-files", "--stage", "--", directory],
            text=True,
            env=_git_env(),
            stderr=subprocess.DEVNULL,
        )
    except (OSError, subprocess.CalledProcessError):
        return False
    for line in output.splitlines():
        metadata, separator, indexed_path = line.partition("\t")
        if separator and indexed_path == directory and metadata.split()[0] == "160000":
            return True
    return False


def _repository_relative_directory(root: Path, directory: str, label: str) -> str:
    repository = root.resolve()
    resolved = (root / directory).resolve()
    try:
        relative = resolved.relative_to(repository)
    except ValueError as error:
        raise ValueError(f"{label} escapes repository: {directory}") from error
    if not relative.parts:
        raise ValueError(f"{label} cannot be the repository root")
    return relative.as_posix()


def _package_manifest(root: Path, directory: str) -> Optional[str]:
    manifest = root / directory / "Package.swift"
    try:
        return manifest.read_text(encoding="utf-8")
    except OSError:
        if _gitlink(root, directory):
            # Gitlinks are external package inputs. The routing checkout does not
            # initialize them, and a Packages/iOS change cannot modify their tree.
            return None
        raise ValueError(f"missing package manifest: {directory}/Package.swift")


def _local_path_dependencies(root: Path, directory: str, manifest: str) -> set[str]:
    declarations = _LOCAL_PATH_DECLARATION_RE.findall(manifest)
    relative_paths = _LOCAL_PATH_DEPENDENCY_RE.findall(manifest)
    if len(declarations) != len(relative_paths):
        raise ValueError(f"could not parse every local dependency in {directory}/Package.swift")

    repository = root.resolve()
    dependencies: set[str] = set()
    for relative in relative_paths:
        resolved = (root / directory / relative).resolve()
        try:
            dependency = resolved.relative_to(repository).as_posix()
        except ValueError as error:
            raise ValueError(f"local dependency escapes repository: {directory} -> {relative}") from error
        dependencies.add(dependency)
    return dependencies


def _native_target(project: str, target_name: str) -> tuple[dict[str, str], str]:
    native_targets = _pbx_objects(_pbx_section(project, "PBXNativeTarget"))
    roots = [identifier for identifier, body in native_targets.items() if _pbx_field(body, "name") == target_name]
    if len(roots) != 1:
        raise ValueError(f"expected one {target_name} native target")
    return native_targets, roots[0]


def _reachable_target_products(project: str, target_name: str = MACOS_PRODUCT_TARGET) -> list[str]:
    native_targets, root = _native_target(project, target_name)
    roots = [root]

    target_dependencies: dict[str, str] = {}
    dependency_ids = {dependency for body in native_targets.values() for dependency in _pbx_list_ids(body, "dependencies")}
    if dependency_ids:
        dependency_objects = _pbx_objects(_pbx_section(project, "PBXTargetDependency"))
        for identifier in dependency_ids:
            body = dependency_objects.get(identifier)
            if body is None:
                raise ValueError(f"missing target dependency {identifier}")
            target = _pbx_reference_id(_pbx_field(body, "target"))
            if target not in native_targets:
                raise ValueError(f"target dependency {identifier} has no local native target")
            target_dependencies[identifier] = target

    products: list[str] = []
    visited: set[str] = set()
    pending = roots[:]
    while pending:
        target = pending.pop()
        if target in visited:
            continue
        visited.add(target)
        body = native_targets[target]
        products.extend(_pbx_list_ids(body, "packageProductDependencies"))
        for dependency in _pbx_list_ids(body, "dependencies"):
            target = target_dependencies.get(dependency)
            if target is None:
                raise ValueError(f"unresolved target dependency {dependency}")
            pending.append(target)
    if not products:
        raise ValueError(f"{target_name} target reaches no package products")
    return products


def macos_ios_package_closure(root: Path) -> frozenset[str]:
    """Return Packages/iOS package directories reachable by the macOS product.

    Xcode's cmux target (plus native targets it depends on) supplies the local
    Swift-package roots. Package.swift path dependencies supply every transitive
    edge. Anything the lightweight parsers cannot prove is rejected so the
    caller can keep conservative macOS routing.
    """
    return frozenset(
        directory
        for directory in local_package_closure(root, MACOS_PRODUCT_TARGET)
        if directory.startswith("Packages/iOS/")
    )


def local_package_closure(root: Path, target_name: str) -> frozenset[str]:
    """Return every local package directory `target_name` can compile."""
    project_path = root / MACOS_XCODE_PROJECT_PATH
    project = project_path.read_text(encoding="utf-8")

    local_references = _pbx_objects(_pbx_section(project, "XCLocalSwiftPackageReference"))
    local_paths = {
        identifier: _repository_relative_directory(
            root,
            _pbx_field(body, "relativePath"),
            "Xcode local package path",
        )
        for identifier, body in local_references.items()
    }
    product_dependencies = _pbx_objects(
        _pbx_section(project, "XCSwiftPackageProductDependency")
    )

    explicit_roots: set[str] = set()
    unowned_products: set[str] = set()
    for identifier in _reachable_target_products(project, target_name):
        body = product_dependencies.get(identifier)
        if body is None:
            raise ValueError(f"missing package product dependency {identifier}")
        product_name = _pbx_field(body, "productName")
        package_reference = _pbx_field(body, "package", required=False)
        if package_reference is None:
            unowned_products.add(product_name)
            continue
        package_path = local_paths.get(_pbx_reference_id(package_reference))
        if package_path is None:
            # The product belongs to an XCRemoteSwiftPackageReference.
            continue
        explicit_roots.add(package_path)

    manifests: dict[str, Optional[str]] = {}

    # Some hand-maintained Xcode product entries omit their package reference.
    # Resolve those from the manifests of Xcode's local package references.
    # Zero or multiple owners means the graph is ambiguous and must fail open.
    local_package_paths = set(local_paths.values())
    for product_name in unowned_products:
        owners: list[str] = []
        for directory in local_package_paths:
            if directory not in manifests:
                manifests[directory] = _package_manifest(root, directory)
            manifest = manifests[directory]
            if manifest is not None and product_name in _PACKAGE_PRODUCT_RE.findall(manifest):
                owners.append(directory)
        if len(owners) != 1:
            raise ValueError(
                f"could not uniquely resolve package product {product_name!r}: {owners}"
            )
        explicit_roots.add(owners[0])

    if not explicit_roots:
        raise ValueError(f"{target_name} target has no readable local package roots")

    visited: set[str] = set()
    pending = list(explicit_roots)
    while pending:
        directory = pending.pop()
        if directory in visited:
            continue
        visited.add(directory)
        if directory not in manifests:
            manifests[directory] = _package_manifest(root, directory)
        manifest = manifests[directory]
        if manifest is None:
            continue
        for dependency in _local_path_dependencies(root, directory, manifest):
            if dependency not in visited:
                pending.append(dependency)

    return frozenset(visited)
