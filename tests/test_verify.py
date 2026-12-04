from __future__ import annotations

import json
import shutil
import tempfile
import unittest
import unittest.mock
from pathlib import Path

from buildlib import hashing, release

from buildsys import bunbuild, package, product, qualify, releaseflow, verify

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
        for path in releaseflow.candidate_inputs(REPO_ROOT):
            dest = root / path.relative_to(REPO_ROOT)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, dest)
        (root / "bootstrap.lock.json").write_text(json.dumps({
            "upstream": {
                "revision": "eb788fcfeac80f6e701a25086672237775e02fe3",
                "distribution_version": "1.4.6-dev.eb788fcf",
                "webkit_revision": "0a29185701b5388b499ea9112f5003a3549e3423",
            }
        }), encoding="utf-8")
        (root / "sources.lock.json").write_text('{"schema_version": 1, "inputs": []}\n', encoding="utf-8")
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
            sources_lock_sha256=hashing.sha256_file(root / "sources.lock.json"),
            extra={"archive": archive.name, "sha256": hashing.sha256_file(archive), "size": archive.stat().st_size, **releaseflow.provenance(root, triple)},
        )
        release.write_manifest(dist, manifest)
        return root

    def test_packaged_provenance_binds_candidate_and_target_tools(self):
        root = self.fixture_root()
        triple = "aarch64-apple-darwin"
        source = root / "source"
        source.mkdir()
        (source / "LICENSE.md").write_text("license", encoding="utf-8")
        build = root / "build"
        build.mkdir()
        shutil.copyfile(root / "tree" / "bin" / "bun", build / "bun")
        (build / "bun").chmod(0o755)
        prepared = {"language": {"source": source, "bootstrap_bun": build / "bootstrap"}, "build_dir": build, "cache_dir": root / "cache", "kache": None}
        with (
            unittest.mock.patch.object(bunbuild, "configure", return_value={"prepared": prepared, "env": {}}),
            unittest.mock.patch.object(bunbuild, "_run_logged") as invoke,
            unittest.mock.patch.object(package.bunbuild, "prepare_build", return_value=prepared),
        ):
            bunbuild.build(root, triple, 2)
            self.assertIn("--osxDeploymentTarget=13.0", invoke.call_args.args[0])
            self.assertIn("--canary=off", invoke.call_args.args[0])
            package.package(root, triple)
        manifest_path = root / "dist" / triple / product.manifest_name("1.4.6-dev.eb788fcf", triple)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["candidate_identity"], releaseflow.candidate_identity(root))
        self.assertEqual(manifest["toolchain"]["owned_tools"]["gluon"]["asset"]["name"], "gluon-aarch64-apple-darwin.tar.xz")
        self.assertNotIn(str(root), json.dumps(manifest))
        with unittest.mock.patch.object(qualify, "qualify", return_value={"checks": []}):
            verify.verify(root, triple)
        patch = root / "patches" / "bun" / "controlled-ninja.patch"
        patch.write_bytes(patch.read_bytes() + b"changed")
        with self.assertRaisesRegex(verify.VerifyError, "candidate_identity"):
            verify.verify(root, triple)

    def test_package_rejects_a_binary_built_before_a_lock_change(self):
        root = self.fixture_root()
        triple = "aarch64-apple-darwin"
        source = root / "source"
        source.mkdir()
        (source / "LICENSE.md").write_text("license", encoding="utf-8")
        build = root / "build"
        build.mkdir()
        shutil.copyfile(root / "tree" / "bin" / "bun", build / "bun")
        (build / "bun").chmod(0o755)
        prepared = {"language": {"source": source, "bootstrap_bun": build / "bootstrap"}, "build_dir": build, "cache_dir": root / "cache", "kache": None}
        with (
            unittest.mock.patch.object(bunbuild, "configure", return_value={"prepared": prepared, "env": {}}),
            unittest.mock.patch.object(bunbuild, "_run_logged"),
            unittest.mock.patch.object(bunbuild, "prepare_build", return_value=prepared),
        ):
            bunbuild.build(root, triple, 2)
            lock = root / ".github" / "tools.lock.json"
            lock.write_bytes(lock.read_bytes() + b" ")
            with self.assertRaisesRegex(package.PackageError, "candidate_identity"):
                package.package(root, triple)
            lock.write_bytes(lock.read_bytes()[:-1])
            (build / "bun").write_text("changed executable", encoding="utf-8")
            with self.assertRaisesRegex(package.PackageError, "executable does not match"):
                package.package(root, triple)
            with (
                unittest.mock.patch.object(bunbuild, "_run_logged", side_effect=bunbuild.BunBuildError("failed")),
                self.assertRaisesRegex(bunbuild.BunBuildError, "failed"),
            ):
                bunbuild.build(root, triple, 2)
            with self.assertRaisesRegex(package.PackageError, "build first"):
                package.package(root, triple)

    def test_verify_qualifies_the_extracted_executable(self):
        root = self.fixture_root()
        with unittest.mock.patch.object(qualify, "qualify", return_value={"checks": []}) as qualified:
            record = verify.verify(root, "aarch64-apple-darwin")
        executable = qualified.call_args.args[2]
        self.assertEqual(executable, root / ".work" / "verify" / "aarch64-apple-darwin" / "extracted" / "bun" / "bin" / "bun")
        self.assertEqual(qualified.call_args.kwargs, {"upstream_version": "1.4.6", "revision": "eb788fcfeac80f6e701a25086672237775e02fe3"})
        self.assertEqual(record["qualification"], {"checks": []})
        self.assertTrue((root / ".work" / "verify" / "aarch64-apple-darwin" / "verify-record.json").is_file())

    def test_verify_fails_when_qualification_fails(self):
        root = self.fixture_root()
        with (
            unittest.mock.patch.object(qualify, "qualify", side_effect=qualify.QualificationError("sqlite: missing")),
            self.assertRaisesRegex(verify.VerifyError, "sqlite: missing"),
        ):
            verify.verify(root, "aarch64-apple-darwin")

    def test_verify_rejects_a_manifest_for_another_source_revision(self):
        root = self.fixture_root()
        manifest_path = root / "dist" / "aarch64-apple-darwin" / product.manifest_name("1.4.6-dev.eb788fcf", "aarch64-apple-darwin")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["source_revision"] = "0" * 40
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        with self.assertRaisesRegex(verify.VerifyError, "pinned upstream Bun revision"):
            verify.verify(root, "aarch64-apple-darwin")

    def test_verify_rejects_archive_bytes_that_no_longer_match_the_manifest(self):
        root = self.fixture_root()
        archive = root / "dist" / "aarch64-apple-darwin" / product.archive_name("1.4.6-dev.eb788fcf", "aarch64-apple-darwin")
        archive.write_bytes(b"corrupt")
        with self.assertRaisesRegex(verify.VerifyError, "SHA-256"):
            verify.verify(root, "aarch64-apple-darwin")


if __name__ == "__main__":
    unittest.main()
