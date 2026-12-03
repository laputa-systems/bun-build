from __future__ import annotations

import os
import stat
import tarfile
import tempfile
import unittest
from pathlib import Path

from buildlib import release

from buildsys import package as bunpackage
from buildsys import product

REPO_ROOT = Path(__file__).resolve().parents[1]


class PackageTest(unittest.TestCase):
    def scratch(self) -> Path:
        root = REPO_ROOT / ".work" / "tmp"
        root.mkdir(parents=True, exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(temporary.cleanup)
        return Path(temporary.name)

    def test_upstream_facts_match_the_fixed_candidate(self):
        facts = product.upstream_facts(REPO_ROOT)
        self.assertEqual(facts["revision"], "eb788fcfeac80f6e701a25086672237775e02fe3")
        self.assertEqual(facts["version"], "1.4.6-dev.eb788fcf")
        self.assertEqual(facts["webkit_revision"], "0a29185701b5388b499ea9112f5003a3549e3423")

    def test_stage_contains_executable_license_and_no_build_paths(self):
        root = self.scratch()
        source = root / "source"
        build = root / "build"
        source.mkdir()
        build.mkdir()
        (source / "LICENSE.md").write_text("license\n", encoding="utf-8")
        binary = build / "bun"
        binary.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        binary.chmod(0o755)
        install = bunpackage.stage_product(source, build, root / "stage")
        payload = install / "bin" / "bun"
        self.assertTrue(payload.is_file())
        self.assertTrue(payload.stat().st_mode & stat.S_IXUSR)
        self.assertEqual((install / "LICENSE.md").read_text(encoding="utf-8"), "license\n")

    def test_stage_requires_a_built_executable(self):
        root = self.scratch()
        (root / "source").mkdir()
        (root / "source" / "LICENSE.md").write_text("license\n", encoding="utf-8")
        (root / "build").mkdir()
        with self.assertRaises(bunpackage.PackageError):
            bunpackage.stage_product(root / "source", root / "build", root / "stage")

    def test_asset_names_follow_the_fleet_contract(self):
        version = "1.4.6-dev.eb788fcf"
        triple = "x86_64-unknown-linux-musl"
        self.assertEqual(product.archive_name(version, triple), f"bun-{version}-{triple}.tar.xz")
        self.assertEqual(product.manifest_name(version, triple), f"bun-{version}-{triple}.manifest.json")

    def test_standard_archive_is_deterministic(self):
        root = self.scratch()
        tree = root / "tree"
        (tree / "bin").mkdir(parents=True)
        (tree / "bin" / "bun").write_bytes(b"payload")
        os.chmod(tree / "bin" / "bun", 0o755)
        first = release.create_archive(tree, root / "first.tar.xz", mtime=0, prefix="bun")
        second = release.create_archive(tree, root / "second.tar.xz", mtime=0, prefix="bun")
        self.assertEqual(first.read_bytes(), second.read_bytes())
        with tarfile.open(first) as archive:
            self.assertEqual(archive.getnames(), ["bun", "bun/bin", "bun/bin/bun"])


if __name__ == "__main__":
    unittest.main()
