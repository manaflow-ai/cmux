#!/usr/bin/env python3
"""prepush-gate.py extract_tar: the hook runs on Python 3.9 (hook_python.sh), whose tarfile before 3.9.17 has no
`filter=`. reusable_perms_drift passed it bare and refused every workflow push on such a host with a TypeError."""

from __future__ import annotations

import importlib.util
import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

GATE = Path(__file__).resolve().parent.parent / "scripts/cmux-next/prepush-gate.py"
spec = importlib.util.spec_from_file_location("prepush_gate_old_python_tar", GATE)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


def archive() -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tar:
        data = b"name: x\n"
        info = tarfile.TarInfo(".github/workflows/x.yml")
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


class OldPythonTar(tarfile.TarFile):
    def extractall(self, path=".", members=None, *, numeric_owner=False):  # 3.9.6's signature: no filter
        return super().extractall(path, members, numeric_owner=numeric_owner)


class ExtractTarTest(unittest.TestCase):
    def test_extracts_where_tarfile_has_no_filter(self) -> None:
        old = mock.Mock(spec=["TarFile"])  # a tarfile module without data_filter
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(gate, "tarfile", old):
            with OldPythonTar.open(fileobj=io.BytesIO(archive())) as tar:
                gate.extract_tar(tar, tmp)
            self.assertEqual((Path(tmp) / ".github/workflows/x.yml").read_text(), "name: x\n")

    def test_extracts_with_the_data_filter_where_it_exists(self) -> None:
        if not hasattr(tarfile, "data_filter"):
            self.skipTest("this tarfile has no data filter")
        with tempfile.TemporaryDirectory() as tmp:
            with tarfile.open(fileobj=io.BytesIO(archive())) as tar, \
                    mock.patch.object(tar, "extractall", wraps=tar.extractall) as call:
                gate.extract_tar(tar, tmp)
            self.assertEqual(call.call_args.kwargs.get("filter"), "data")


if __name__ == "__main__":
    unittest.main()
