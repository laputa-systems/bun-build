from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path
from typing import cast

from buildlib import hashing, release

from buildsys import product, verify

REPO_ROOT = Path(__file__).resolve().parents[1]


class VerifyTest(unittest.TestCase):
    def scratch(self) -> Path:
        root = REPO_ROOT / ".work" / "tmp"
        root.mkdir(parents=True, exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(temporary.cleanup)
        return Path(temporary.name)

    def fixture_root(self) -> Path:
        root = self.scratch()
        (root / "bootstrap.lock.json").write_text(json.dumps({
            "upstream": {
                "revision": "eb788fcfeac80f6e701a25086672237775e02fe3",
                "distribution_version": "1.4.6-dev.eb788fcf",
                "webkit_revision": "0a29185701b5388b499ea9112f5003a3549e3423",
            }
        }), encoding="utf-8")
        triple = "aarch64-apple-darwin"
        tree = root / "tree"
        (tree / "bin").mkdir(parents=True)
        executable = tree / "bin" / "bun"
        executable.write_text("""#!/bin/sh
if [ "$1" = --version ]; then echo 1.4.6; exit 0; fi
if [ "$1" = --revision ]; then echo 1.4.6+eb788fcfe; exit 0; fi
if [ "$1" = -e ]; then echo 42; exit 0; fi
exit 1
""", encoding="utf-8")
        executable.chmod(0o755)
        dist = root / "dist" / triple
        dist.mkdir(parents=True)
        archive = dist / product.archive_name("1.4.6-dev.eb788fcf", triple)
        release.create_archive(tree, archive, mtime=0, prefix="bun")
        manifest = release.build_manifest(
            product="bun",
            version="1.4.6-dev.eb788fcf",
            target=triple,
            source_revision="eb788fcfeac80f6e701a25086672237775e02fe3",
            sources_lock_sha256="0" * 64,
            extra={"archive": archive.name, "sha256": hashing.sha256_file(archive), "size": archive.stat().st_size},
        )
        release.write_manifest(dist, manifest)
        return root

    def test_verify_extracts_and_checks_version_revision_javascript_and_typescript(self):
        root = self.fixture_root()
        record = verify.verify(root, "aarch64-apple-darwin")
        checks = cast(list[dict[str, object]], record["checks"])
        self.assertEqual([check["name"] for check in checks], ["version", "revision", "javascript", "typescript"])
        self.assertTrue(all(check["exit"] == 0 for check in checks))
        self.assertTrue((root / ".work" / "verify" / "aarch64-apple-darwin" / "verify-record.json").is_file())

    def test_verify_rejects_archive_bytes_that_no_longer_match_the_manifest(self):
        root = self.fixture_root()
        archive = root / "dist" / "aarch64-apple-darwin" / product.archive_name("1.4.6-dev.eb788fcf", "aarch64-apple-darwin")
        archive.write_bytes(b"corrupt")
        with self.assertRaisesRegex(verify.VerifyError, "SHA-256"):
            verify.verify(root, "aarch64-apple-darwin")


if __name__ == "__main__":
    unittest.main()
