"""Validate the protected branch's upload-only request before checking out any app code."""
import json
import re
import sys
from pathlib import Path


def fields(pairs):
    if len(pairs) != len(dict(pairs)):
        raise ValueError("Duplicate upload request key")
    return dict(pairs)


def parse(text):
    request = json.loads(text, object_pairs_hook=fields)
    if not isinstance(request, dict) or set(request) != {"sha", "version", "build_number"}:
        raise ValueError("Expected only sha, version and build_number")
    for field, pattern in (("sha", "[0-9a-f]{40}"), ("version", r"[0-9]+\.[0-9]+\.[0-9]+"),
                           ("build_number", "[1-9][0-9]{13}")):
        if not isinstance(request[field], str) or not re.fullmatch(pattern, request[field]):
            raise ValueError(f"Invalid {field}")
    return request


if __name__ == "__main__":
    for key, value in parse(Path(".github/ios-appstore-upload.json").read_text()).items():
        print(f"{key}={value}")
