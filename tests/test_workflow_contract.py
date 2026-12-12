"""B7: candidate deduplication, requalification, failure preservation, release ref gating and exact asset transfer."""

from __future__ import annotations

import json
import shutil
import tempfile
import unittest
from pathlib import Path

from buildlib import hashing, release

from buildsys import product, releaseflow

REPO_ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"
REVISION = "eb788fcfeac80f6e701a25086672237775e02fe3"
VERSION = "1.4.6-dev.eb788fcf"
TRIPLES = ["aarch64-apple-darwin", "x86_64-unknown-linux-musl"]


def scratch(test: unittest.TestCase) -> Path:
    base = REPO_ROOT / ".work" / "tmp"
    base.mkdir(parents=True, exist_ok=True)
    temporary = tempfile.TemporaryDirectory(dir=base)
    test.addCleanup(temporary.cleanup)
    return Path(temporary.name)


def job(workflow: str, name: str) -> str:
    text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
    start = text.index(f"\n  {name}:\n")
    following = [index for index in (text.find(f"\n  {other}:\n", start + 1) for other in _job_names(text)) if index > start]
    return text[start : min(following) if following else len(text)]


def _job_names(text: str) -> list[str]:
    jobs = text[text.index("\njobs:\n") :]
    return [line.strip().rstrip(":") for line in jobs.splitlines() if line.startswith("  ") and not line.startswith("   ") and line.rstrip().endswith(":")]


class CandidateIdentityTest(unittest.TestCase):
    def candidate_root(self) -> Path:
        root = scratch(self) / "checkout"
        for path in releaseflow.candidate_inputs(REPO_ROOT):
            destination = root / path.relative_to(REPO_ROOT)
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, destination)
        return root

    def test_an_unchanged_candidate_keeps_its_identity_and_deduplicates(self):
        root = self.candidate_root()
        self.assertEqual(releaseflow.candidate_identity(root), releaseflow.candidate_identity(REPO_ROOT))
        self.assertEqual(releaseflow.candidate_identity(root), releaseflow.candidate_identity(root))
        resolve = job("tip-check.yml", "resolve")
        self.assertIn("key: qualified-${{ steps.identity.outputs.candidate }}", resolve)
        self.assertIn("lookup-only: true", resolve)
        self.assertIn("if: needs.resolve.outputs.qualified != 'true'", job("tip-check.yml", "qualify"))

    def test_a_changed_input_requires_requalification(self):
        root = self.candidate_root()
        original = releaseflow.candidate_identity(root)
        lock = root / "sources.lock.json"
        lock.write_bytes(lock.read_bytes() + b" ")
        changed_lock = releaseflow.candidate_identity(root)
        self.assertNotEqual(changed_lock, original)
        (root / "patches" / "bun" / "added.patch").write_text("--- a\n+++ b\n", encoding="utf-8")
        self.assertNotIn(releaseflow.candidate_identity(root), {original, changed_lock})
        qualify = job("tip-check.yml", "qualify")
        self.assertIn('test "$(sh bootstrap/buildlib-run -- build.py candidate-id)" = "$CANDIDATE"', qualify)

    def test_a_missing_candidate_input_is_an_error(self):
        root = self.candidate_root()
        (root / "bootstrap.lock.json").unlink()
        with self.assertRaisesRegex(releaseflow.ReleaseFlowError, "missing"):
            releaseflow.candidate_identity(root)

    def test_resolved_candidate_preserves_identity_after_artifact_transfer(self):
        resolve = job("tip-check.yml", "resolve")
        uploaded = resolve.split("path: |\n", 1)[1].split("          include-hidden-files: true\n", 1)[0].splitlines()
        paths = {line.strip() for line in uploaded}
        self.assertEqual(paths, {"sources.lock.json", "bootstrap.lock.json", ".github/tools.lock.json"})
        resolved = self.candidate_root()
        qualified = self.candidate_root()
        for path in paths:
            locked = resolved / path
            locked.write_bytes(locked.read_bytes() + b" ")
            shutil.copyfile(locked, qualified / path)
        self.assertEqual(releaseflow.candidate_identity(qualified), releaseflow.candidate_identity(resolved))

    def test_a_failed_candidate_is_preserved_and_never_recorded_as_qualified(self):
        qualify = job("tip-check.yml", "qualify")
        self.assertIn("if: failure()", qualify)
        self.assertIn("name: failed-candidate-${{ needs.resolve.outputs.candidate }}-${{ matrix.target }}-${{ github.run_attempt }}", qualify)
        for preserved in ("sources.lock.json", "bootstrap.lock.json", "qualification.json"):
            self.assertIn(preserved, qualify)
        record = job("tip-check.yml", "record")
        self.assertIn("needs: [resolve, qualify]", record)
        self.assertNotIn("always()", record)
        self.assertNotIn("failure()", record)
        self.assertIn("key: qualified-${{ needs.resolve.outputs.candidate }}", record)


class ReleaseRefTest(unittest.TestCase):
    def test_only_a_dispatch_of_the_default_branch_releases(self):
        releaseflow.check_release_ref("workflow_dispatch", "refs/heads/main", "main")
        for event, ref, default in (
            ("push", "refs/heads/main", "main"),
            ("workflow_dispatch", "refs/heads/feature", "main"),
            ("workflow_dispatch", "refs/tags/release-1", "main"),
            ("workflow_dispatch", "refs/heads/main", ""),
        ):
            with self.subTest(event=event, ref=ref, default=default), self.assertRaises(releaseflow.ReleaseFlowError):
                releaseflow.check_release_ref(event, ref, default)

    def test_every_release_job_waits_for_the_preflight(self):
        text = (WORKFLOWS / "release.yml").read_text(encoding="utf-8")
        self.assertIn("on:\n  workflow_dispatch:\n\n", text)
        preflight = job("release.yml", "preflight")
        before_checkout = preflight[:preflight.index("uses: actions/checkout")]
        self.assertIn("if: github.ref != format('refs/heads/{0}', github.event.repository.default_branch)\n        run: exit 1", before_checkout)
        self.assertIn("build.py release-preflight", preflight)
        self.assertIn("build.py release-preflight", job("release.yml", "release"))
        for name in _job_names(text):
            if name != "preflight":
                self.assertRegex(job("release.yml", name), r"needs: (preflight|\[preflight)")


class ReleaseAssetTest(unittest.TestCase):
    def dist_root(self) -> Path:
        root = scratch(self)
        for path in releaseflow.candidate_inputs(REPO_ROOT):
            destination = root / path.relative_to(REPO_ROOT)
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, destination)
        for triple in TRIPLES:
            tree = root / "tree" / triple / "bin"
            tree.mkdir(parents=True)
            (tree / "bun").write_text(f"bun for {triple}\n", encoding="utf-8")
            dist = root / "dist" / triple
            dist.mkdir(parents=True)
            archive = dist / product.archive_name(VERSION, triple)
            release.create_archive(tree.parent, archive, mtime=0, prefix="bun")
            release.write_manifest(dist, release.build_manifest(
                product="bun",
                version=VERSION,
                target=triple,
                source_revision=REVISION,
                sources_lock_sha256=hashing.sha256_file(root / "sources.lock.json"),
                extra={"archive": archive.name, "sha256": hashing.sha256_file(archive), "size": archive.stat().st_size, **releaseflow.provenance(root, triple)},
            ))
        return root

    def test_assembled_bytes_are_the_built_bytes(self):
        root = self.dist_root()
        destination = releaseflow.assemble(root, TRIPLES)
        for triple in TRIPLES:
            built = root / "dist" / triple / product.archive_name(VERSION, triple)
            self.assertEqual(hashing.sha256_file(destination / built.name), hashing.sha256_file(built))
        self.assertEqual(set(releaseflow.check_release(root, destination, TRIPLES)), set(TRIPLES))
        self.assertEqual(len((destination / "SHA256SUMS").read_text(encoding="utf-8").splitlines()), 2 * len(TRIPLES))

    def test_a_changed_byte_after_assembly_fails(self):
        root = self.dist_root()
        destination = releaseflow.assemble(root, TRIPLES)
        archive = destination / product.archive_name(VERSION, TRIPLES[0])
        data = bytearray(archive.read_bytes())
        data[-1] ^= 1
        archive.write_bytes(bytes(data))
        with self.assertRaisesRegex(releaseflow.ReleaseFlowError, "digest mismatch"):
            releaseflow.check_release(root, destination, TRIPLES)

    def test_an_unlisted_asset_fails(self):
        root = self.dist_root()
        destination = releaseflow.assemble(root, TRIPLES)
        (destination / "extra.txt").write_text("extra\n", encoding="utf-8")
        with self.assertRaisesRegex(releaseflow.ReleaseFlowError, "does not cover"):
            releaseflow.check_release(root, destination, TRIPLES)

    def test_targets_built_from_different_sources_do_not_assemble(self):
        root = self.dist_root()
        manifest_path = root / "dist" / TRIPLES[1] / product.manifest_name(VERSION, TRIPLES[1])
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["source_revision"] = "0" * 40
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        with self.assertRaisesRegex(releaseflow.ReleaseFlowError, "disagree on source_revision"):
            releaseflow.assemble(root, TRIPLES)

    def test_assemble_rejects_changed_candidate_and_manifest_provenance(self):
        for field in ("candidate_identity", "build_repository_revision", "toolchain"):
            with self.subTest(field=field):
                root = self.dist_root()
                manifest_path = root / "dist" / TRIPLES[1] / product.manifest_name(VERSION, TRIPLES[1])
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                manifest[field] = "changed"
                manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
                with self.assertRaisesRegex(releaseflow.ReleaseFlowError, field):
                    releaseflow.assemble(root, TRIPLES)
        root = self.dist_root()
        tools = root / ".github" / "tools.lock.json"
        tools.write_bytes(tools.read_bytes() + b" ")
        with self.assertRaisesRegex(releaseflow.ReleaseFlowError, "candidate_identity"):
            releaseflow.assemble(root, TRIPLES)

    def test_a_missing_target_does_not_assemble(self):
        root = self.dist_root()
        shutil.rmtree(root / "dist" / TRIPLES[1])
        with self.assertRaisesRegex(releaseflow.ReleaseFlowError, "expected one"):
            releaseflow.assemble(root, TRIPLES)

    def test_the_workflow_publishes_only_checked_assembled_bytes(self):
        assemble = job("release.yml", "assemble")
        self.assertIn("build.py assemble", assemble)
        self.assertIn("sha256sum -c SHA256SUMS", assemble)
        self.assertIn("build.py verify --target \"$TARGET\" --dist dist/release", job("release.yml", "smoke"))
        publish = job("release.yml", "release")
        self.assertIn("needs: [preflight, assemble, smoke]", publish)
        self.assertIn("sha256sum -c SHA256SUMS", publish)
        self.assertIn("cmp dist/release/SHA256SUMS", publish)


if __name__ == "__main__":
    unittest.main()
