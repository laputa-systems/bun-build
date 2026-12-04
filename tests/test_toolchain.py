from __future__ import annotations

import hashlib
import io
import json
import shutil
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from buildsys import toolchain, webkit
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

    def test_https_transport_requires_an_executable_helper(self):
        scratch = REPO_ROOT / ".work" / "tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as raw:
            root = Path(raw)
            owned = root / "owned"
            host = root / "host"
            for directory in (owned, host):
                (directory / "helpers").mkdir(parents=True)
                git = directory / "git"
                git.write_text('#!/bin/sh\nprintf "%s\\n" "${0%/*}/helpers"\n', encoding="utf-8")
                git.chmod(0o755)
            helper = host / "helpers" / "git-remote-https"
            helper.touch()
            with patch.dict("os.environ", {"PATH": str(host)}):
                git = owned / "git"
                env = webkit._git_environment(git)
                with self.assertRaisesRegex(WebKitError, "HTTPS transport is unavailable"):
                    webkit._https_helper(git, root, env)
                helper.chmod(0o755)
                self.assertEqual(webkit._https_helper(git, root, env), helper)

    def test_restored_checkout_refreshes_stats_and_still_rejects_tracked_changes(self):
        executable = shutil.which("git")
        if executable is None:
            self.skipTest("a host Git is required for the restored checkout fixture")
        git = Path(executable)
        env = webkit._git_environment(git)
        scratch = REPO_ROOT / ".work" / "tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as raw:
            source = Path(raw) / "source"
            source.mkdir()
            webkit._git(git, source, "init", "-q", "--object-format=sha1", env=env)
            (source / "fixture").write_text("pinned\n", encoding="utf-8")
            webkit._git(git, source, "add", "fixture", env=env)
            webkit._git(git, source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                        "commit", "-qm", "source", env=env)
            revision = webkit._git(git, source, "rev-parse", "HEAD", env=env)
            (source / ".git" / "buildsys-webkit").write_text(revision + "\n", encoding="utf-8")

            restored = Path(raw) / "restored"
            shutil.copytree(source, restored, symlinks=True)
            fixture = restored / "fixture"
            self.assertNotEqual((source / "fixture").stat().st_ino, fixture.stat().st_ino)
            (restored / "generated").touch()
            (restored / ".git" / "index.lock").touch()
            self.assertTrue(webkit._valid_checkout(git, restored, revision, env))
            (restored / ".git" / "index.lock").unlink()

            fixture.write_text("edited\n", encoding="utf-8")
            self.assertFalse(webkit._valid_checkout(git, restored, revision, env))
            webkit._git(git, restored, "add", "fixture", env=env)
            shutil.copy2(source / "fixture", fixture)
            self.assertFalse(webkit._valid_checkout(git, restored, revision, env))

    def test_https_helper_is_scoped_and_unverified_checkout_is_removed(self):
        git_executable = shutil.which("git")
        if git_executable is None:
            self.skipTest("a host Git is required for the shallow fetch fixture")
        git = Path(git_executable)
        scratch = REPO_ROOT / ".work" / "tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as raw:
            root = Path(raw)
            donor = root / "donor"
            donor.mkdir()
            env = webkit._git_environment(git)
            git_command = webkit._git
            git_command(git, donor, "init", "-q", "--object-format=sha1", env=env)
            (donor / "fixture").write_text("locked source\n", encoding="utf-8")
            git_command(git, donor, "add", "fixture", env=env)
            git_command(git, donor, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                        "commit", "-qm", "source", env=env)
            head = git_command(git, donor, "rev-parse", "HEAD", env=env)
            wrong = "1" * 40
            for revision in (head, wrong):
                git_command(git, donor, "tag", f"autobuild-{revision}", env=env)
            helper = root / "git-remote-https"
            helper.touch()

            def git_with_local_transport(executable: Path, cwd: Path, *args: str, env: dict[str, str]) -> str:
                self.assertEqual(executable, git)
                self.assertEqual(env["GIT_CONFIG_NOSYSTEM"], "1")
                self.assertNotIn("GIT_CONFIG_COUNT", env)
                if args[0] == "fetch":
                    helper_link = Path(env["GIT_EXEC_PATH"]) / helper.name
                    self.assertEqual(helper_link.readlink(), helper)
                    self.assertEqual(env["GIT_ALLOW_PROTOCOL"], "https")
                    return git_command(
                        executable, cwd, *args[:3], donor.as_uri(), args[-1],
                        env={**env, "GIT_ALLOW_PROTOCOL": "file"},
                    )
                self.assertNotIn("GIT_EXEC_PATH", env)
                return git_command(executable, cwd, *args, env=env)

            with (
                patch.object(webkit, "owned_tool_bin", return_value=git.parent),
                patch.object(webkit, "_https_helper", return_value=helper),
                patch.object(webkit, "_git", side_effect=git_with_local_transport),
                patch.dict("os.environ", {"GIT_CONFIG_COUNT": "1", "GIT_EXEC_PATH": str(root / "wrong-exec")}),
            ):
                for revision in (head, wrong):
                    (root / "bootstrap.lock.json").write_text(
                        json.dumps({"upstream": {"webkit_revision": revision}}), encoding="utf-8",
                    )
                    if revision == head:
                        result = webkit.prepare_webkit(root, "x86_64-unknown-linux-musl")
                        self.assertEqual((result / "fixture").read_text(encoding="utf-8"), "locked source\n")
                        self.assertEqual(git_command(git, result, "rev-parse", "--is-shallow-repository", env=env), "true")
                        self.assertFalse(list((result / ".git").glob("https-*")))
                    else:
                        with self.assertRaisesRegex(WebKitError, f"not pinned {wrong}"):
                            webkit.prepare_webkit(root, "x86_64-unknown-linux-musl")
            self.assertEqual([entry.name for entry in (root / ".work" / "src").iterdir()], [f"webkit-{head}"])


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
