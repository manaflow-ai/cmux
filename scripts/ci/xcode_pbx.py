#!/usr/bin/env python3
"""Read an Xcode project.pbxproj: its sections, objects, fields, lists and the package products a native target reaches.

Moved out of detect_ci_change_areas.py unchanged so the router stays under its R6 cap (tests/test_ci_routers_ratchet.py:
the routers only shrink). The router and nightly_build_inputs.py reach these through detect_ci_change_areas."""
from __future__ import annotations

import re
from typing import Optional

_PBX_OBJECT_RE = re.compile(
    r"(?m)^[ \t]*([A-Za-z0-9]+)\s+/\*[^*]*\*/\s*=\s*\{([\s\S]*?)\};[ \t]*$"
)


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
    matches = re.findall(
        rf"(?:^|;)\s*{re.escape(field)}\s*=\s*([^;]+);",
        body,
        flags=re.MULTILINE,
    )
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
    matches = re.findall(
        rf"(?:^|;)\s*{re.escape(field)}\s*=\s*\(([\s\S]*?)\);",
        body,
        flags=re.MULTILINE,
    )
    if len(matches) > 1:
        raise ValueError(f"duplicate pbx list {field}")
    if not matches:
        if required:
            raise ValueError(f"missing pbx list {field}")
        if re.search(
            rf"(?:^|;)\s*{re.escape(field)}\s*=",
            body,
            flags=re.MULTILINE,
        ):
            raise ValueError(f"unreadable pbx list {field}")
        return []
    identifiers: list[str] = []
    for entry in matches[0].split(","):
        if not entry.strip():
            continue
        identifiers.append(_pbx_reference_id(entry))
    return identifiers


def _native_target(project: str, target_name: str) -> tuple[dict[str, str], str]:
    native_targets = _pbx_objects(_pbx_section(project, "PBXNativeTarget"))
    roots = [
        identifier
        for identifier, body in native_targets.items()
        if _pbx_field(body, "name") == target_name
    ]
    if len(roots) != 1:
        raise ValueError(f"expected one {target_name} native target")
    return native_targets, roots[0]


def _reachable_target_products(project: str, target_name: str) -> list[str]:
    native_targets, root = _native_target(project, target_name)
    roots = [root]

    target_dependencies: dict[str, str] = {}
    dependency_ids = {
        dependency
        for body in native_targets.values()
        for dependency in _pbx_list_ids(body, "dependencies")
    }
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
