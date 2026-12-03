from __future__ import annotations

import hashlib
import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from buildsys import toolchain
from buildsys.toolchain import vendored_source_identity
from buildsys.webkit import WebKitError, webkit_revision

REPO_ROOT = Path(__file__).resolve().parents[1]


class VendoredSourceIdentityTest(unittest.TestCase):
    def test_matches_upstream_identity_algorithm(self):
        commit = "ed81866f163f0c7026aa6fd8388adf37242eb32a"
        patches = ["first\r\npatch", "second\npatch"]
        digest = hashlib.sha256()
        digest.update(commit.encode())
        for content in patches:
            digest.update(b"\0")
            digest.update(content.replace("\r\n", "\n").encode())
        self.assertEqual(vendored_source_identity(commit, patches), digest.hexdigest()[:16])

    def test_patch_content_changes_identity(self):
        commit = "725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e"
        self.assertNotEqual(vendored_source_identity(commit, ["a"]), vendored_source_identity(commit, ["b"]))

class WebKitRevisionContractTest(unittest.TestCase):
    def test_rejects_invalid_revision_shape(self):
        with (
            patch("pathlib.Path.read_text", return_value='{"upstream":{"webkit_revision":"not-a-commit"}}'),
            self.assertRaises(WebKitError),
        ):
            webkit_revision(__import__("pathlib").Path("/unused"))


class LinuxHeadersTest(unittest.TestCase):
    def scratch(self) -> Path:
        root = REPO_ROOT / ".work" / "tmp"
        root.mkdir(parents=True, exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(temporary.cleanup)
        return Path(temporary.name)

    def test_install_linux_headers_merges_usr_include(self):
        root = self.scratch()
        payload = root / "payload" / "usr" / "include" / "linux"
        payload.mkdir(parents=True)
        (payload / "fs.h").write_text("/* fixture */\n", encoding="utf-8")
        archive = root / "headers.tar.gz"
        with tarfile.open(archive, "w:gz") as bundle:
            bundle.add(root / "payload" / "usr", arcname="usr")
        sysroot = root / "sysroot"
        (sysroot / "usr" / "include").mkdir(parents=True)
        toolchain.install_linux_headers(archive, sysroot)
        self.assertTrue((sysroot / "usr" / "include" / "linux" / "fs.h").is_file())

    def test_install_linux_headers_rejects_an_archive_without_kernel_headers(self):
        root = self.scratch()
        archive = root / "empty.tar.gz"
        with tarfile.open(archive, "w:gz") as bundle:
            data = b"fixture"
            member = tarfile.TarInfo("usr/include/stdio.h")
            member.size = len(data)
            bundle.addfile(member, io.BytesIO(data))
        with self.assertRaisesRegex(toolchain.ToolchainError, "linux/fs.h"):
            toolchain.install_linux_headers(archive, root / "sysroot")


if __name__ == "__main__":
    unittest.main()
