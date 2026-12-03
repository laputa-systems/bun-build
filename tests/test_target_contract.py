"""B6: each release target's executable contract and its configure inputs."""

from __future__ import annotations

import unittest
import unittest.mock
from pathlib import Path

from buildlib import targets as shared_targets

from buildsys import bunbuild, qualify, toolchain

ELF_GOOD = {"pie": True, "stack_nx": True, "rpaths": [], "leaked_paths": [], "dependencies": ["libc.so"]}
DARWIN_GOOD = {
    "arch": "arm64",
    "pie": True,
    "rpaths": [],
    "leaked_paths": [],
    "platform": "macos",
    "minos": toolchain.MACOS_DEPLOYMENT_TARGET,
    "dependencies": ["/usr/lib/libSystem.B.dylib", "/usr/lib/libc++.1.dylib", "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"],
}


def good_facts(triple: str) -> dict[str, object]:
    if triple.endswith("apple-darwin"):
        return dict(DARWIN_GOOD)
    arch = triple.split("-", 1)[0]
    return {**ELF_GOOD, "arch": arch, "interpreter": f"/lib/ld-musl-{arch}.so.1"}


class TargetContractTest(unittest.TestCase):
    def test_every_release_target_has_a_build_configuration(self):
        for triple in shared_targets.TRIPLES:
            with self.subTest(triple=triple):
                config = bunbuild.target_config(triple)
                self.assertIn(config["arch"], {"x64", "aarch64"})

    def test_a_conforming_executable_passes_on_every_target(self):
        for triple in shared_targets.TRIPLES:
            with self.subTest(triple=triple):
                self.assertEqual(qualify.binary_failures(triple, good_facts(triple)), [])

    def test_an_executable_for_another_architecture_fails(self):
        for triple in shared_targets.TRIPLES:
            with self.subTest(triple=triple):
                facts = good_facts(triple)
                facts["arch"] = "x86_64" if facts["arch"] != "x86_64" else "aarch64"
                self.assertIn("architecture", " ".join(qualify.binary_failures(triple, facts)))

    def test_search_paths_and_position_dependence_fail_on_every_target(self):
        for triple in shared_targets.TRIPLES:
            with self.subTest(triple=triple):
                failures = qualify.binary_failures(triple, {**good_facts(triple), "pie": False, "rpaths": ["@loader_path/../lib"]})
                self.assertEqual(len(failures), 2)

    def test_linux_requires_the_musl_loader_and_a_non_executable_stack(self):
        for triple in ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"):
            with self.subTest(triple=triple):
                facts = {**good_facts(triple), "interpreter": "/lib/ld-linux-aarch64.so.1", "stack_nx": False}
                self.assertEqual(len(qualify.binary_failures(triple, facts)), 2)

    def test_darwin_requires_the_pinned_deployment_target_and_system_libraries(self):
        triple = "aarch64-apple-darwin"
        newer = {**good_facts(triple), "minos": "15.0"}
        self.assertIn("expected macos 13.0", " ".join(qualify.binary_failures(triple, newer)))
        foreign = {**good_facts(triple), "dependencies": ["/usr/lib/libSystem.B.dylib", "/opt/homebrew/lib/libicuuc.77.dylib"]}
        self.assertIn("/opt/homebrew/lib/libicuuc.77.dylib", " ".join(qualify.binary_failures(triple, foreign)))

    def test_darwin_builds_against_the_pinned_deployment_target(self):
        prepared: dict[str, object] = {
            "cache_dir": Path("/cache"),
            "language": {"rust": Path("/rust"), "bootstrap_bun": Path("/bun/bun"), "cargo_home": Path("/cargo"), "bun_install_cache": Path("/bic")},
            "llvm_bin": Path("/llvm/bin"),
            "gluon_bin": Path("/gluon"),
            "cmake_bin": Path("/cmake"),
            "git_bin": Path("/git"),
            "webkit": Path("/webkit"),
            "sysroot": None,
            "kache": None,
        }
        with (
            unittest.mock.patch.object(toolchain, "darwin_sdk", return_value="/sdk"),
            unittest.mock.patch.object(bunbuild, "upstream_revision", return_value="0" * 40),
        ):
            env = bunbuild.build_environment(prepared, "aarch64-apple-darwin", Path("/root"))
        self.assertEqual(env["SDKROOT"], "/sdk")
        self.assertEqual(env["MACOSX_DEPLOYMENT_TARGET"], "13.0")


if __name__ == "__main__":
    unittest.main()
