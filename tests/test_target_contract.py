"""B6: each release target's executable contract and its configure inputs."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
import unittest.mock
from pathlib import Path

from buildlib import targets as shared_targets

from buildsys import bunbuild, cpufloor, qualify, toolchain
from buildsys.targets import SUPPORTED_TRIPLES

REPO_ROOT = Path(__file__).resolve().parents[1]

ELF_GOOD = {"pie": False, "stack_nx": True, "rpaths": [], "leaked_paths": [], "dependencies": [], "interpreter": None}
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
    return {**ELF_GOOD, "arch": triple.split("-", 1)[0]}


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

    def test_search_paths_fail_on_every_target(self):
        for triple in shared_targets.TRIPLES:
            with self.subTest(triple=triple):
                failures = qualify.binary_failures(triple, {**good_facts(triple), "rpaths": ["/opt/lib"]})
                self.assertEqual(len(failures), 1)

    def test_linux_must_be_fully_static_with_a_non_executable_stack(self):
        for triple in ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"):
            with self.subTest(triple=triple):
                arch = triple.split("-", 1)[0]
                dynamic = {**good_facts(triple), "interpreter": f"/lib/ld-musl-{arch}.so.1", "dependencies": ["libc.so"], "stack_nx": False}
                self.assertEqual(len(qualify.binary_failures(triple, dynamic)), 3)

    def test_linux_static_executables_need_not_be_position_independent(self):
        self.assertEqual(qualify.binary_failures("x86_64-unknown-linux-musl", {**good_facts("x86_64-unknown-linux-musl"), "pie": False}), [])

    def test_darwin_requires_position_independence(self):
        failures = qualify.binary_failures("aarch64-apple-darwin", {**good_facts("aarch64-apple-darwin"), "pie": False})
        self.assertIn("position independent", " ".join(failures))

    def test_linux_requires_native_loading_to_fail_cleanly_and_darwin_to_work(self):
        for triple in shared_targets.TRIPLES:
            with self.subTest(triple=triple):
                checks = {check.name: check for check in qualify.functional_checks("1.4.6", "0" * 40, triple)}
                for name in ("napi", "ffi"):
                    if triple.endswith("linux-musl"):
                        self.assertFalse(checks[name].succeeds)
                        self.assertEqual(checks[name].stderr, qualify.STATIC_DLOPEN_ERROR)
                    else:
                        self.assertTrue(checks[name].succeeds)

    def test_a_crash_instead_of_a_dlopen_error_fails_qualification(self):
        check = qualify.functional_checks("1.4.6", "0" * 40, "x86_64-unknown-linux-musl")
        napi = next(c for c in check if c.name == "napi")
        crashed = subprocess.CompletedProcess([], -11, "", "")
        self.assertIn("lacks", str(qualify.check_failure(napi, crashed)))
        refused = subprocess.CompletedProcess([], 1, "", f"error: {qualify.STATIC_DLOPEN_ERROR}\n")
        self.assertIsNone(qualify.check_failure(napi, refused))

    def test_darwin_requires_the_pinned_deployment_target_and_system_libraries(self):
        triple = "aarch64-apple-darwin"
        newer = {**good_facts(triple), "minos": "15.0"}
        self.assertIn("expected macos 13.0", " ".join(qualify.binary_failures(triple, newer)))
        foreign = {**good_facts(triple), "dependencies": ["/usr/lib/libSystem.B.dylib", "/opt/homebrew/lib/libicuuc.77.dylib"]}
        self.assertIn("/opt/homebrew/lib/libicuuc.77.dylib", " ".join(qualify.binary_failures(triple, foreign)))

    def test_linux_icu_uses_the_target_architecture(self):
        for triple, machine in (("x86_64-unknown-linux-musl", "x86_64"), ("aarch64-unknown-linux-musl", "aarch64")):
            with self.subTest(triple=triple), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = root / "icu.tgz"
                archive.write_bytes(b"archive")
                icu = root / "webkit" / "icu"
                icu.mkdir(parents=True)
                for name in ("source.json", "udata-decompress-hook.patch", "decnum-allocation-failure.patch"):
                    (icu / name).write_text("fixture", encoding="utf-8")

                def extract(_archive, destination):
                    source = destination / "source"
                    source.mkdir(parents=True)
                    (source / "configure").touch()

                with (
                    unittest.mock.patch.object(toolchain, "extract_tar", side_effect=extract),
                    unittest.mock.patch.object(bunbuild.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")),
                    unittest.mock.patch.object(bunbuild, "_checked_run", side_effect=RuntimeError("configured")) as run,
                    self.assertRaisesRegex(RuntimeError, "configured"),
                ):
                    bunbuild.prepare_icu(root, triple, {"icu4c": archive}, root / "webkit", Path("/llvm/bin"), Path("/sysroot"))
                env = run.call_args.kwargs["env"]
                self.assertEqual(env["CC"], f"/llvm/bin/clang --target={machine}-alpine-linux-musl --sysroot=/sysroot")
                self.assertEqual(env["CXX"], f"/llvm/bin/clang++ --target={machine}-alpine-linux-musl --sysroot=/sysroot")
                floor = " ".join(cpufloor.cflags(triple))
                self.assertIn(floor, env["CFLAGS"])
                self.assertIn(floor, env["CXXFLAGS"])

    def test_every_target_has_the_fleet_cpu_floor(self):
        self.assertEqual(set(cpufloor.CFLAGS), set(SUPPORTED_TRIPLES))
        self.assertEqual(set(cpufloor.RUSTFLAGS), set(SUPPORTED_TRIPLES))
        self.assertEqual(cpufloor.cflags("x86_64-unknown-linux-musl"), ["-march=x86-64-v3", "-madx", "-maes", "-mpclmul"])
        self.assertEqual(cpufloor.cflags("aarch64-unknown-linux-musl"), ["-march=armv8-a+crypto"])
        self.assertEqual(cpufloor.cflags("aarch64-apple-darwin"), ["-mcpu=apple-m1"])

    def test_bun_driver_builds_at_the_fleet_cpu_floor(self):
        patch = (REPO_ROOT / "patches" / "bun" / "cpu-floor.patch").read_text(encoding="utf-8")
        added = "\n".join(line for line in patch.splitlines() if line.startswith("+"))
        removed = "\n".join(line for line in patch.splitlines() if line.startswith("-"))
        x64 = ", ".join(f'"{flag}"' for flag in cpufloor.cflags("x86_64-unknown-linux-musl"))
        self.assertIn(f"flag: [{x64}],", added)
        self.assertIn('flag: "-march=nehalem",', removed)
        self.assertIn('flag: "-march=armv8-a+crc+crypto",', added)
        self.assertIn('"-madx": "adx", "-maes": "aes", "-mpclmul": "pclmulqdq"', added)
        self.assertIn("cpu-floor.patch", toolchain.BUN_PATCHES)
        x64_args = bunbuild._driver_args(Path("/bun"), "x86_64-unknown-linux-musl", Path("/build"), Path("/cache"))
        self.assertIn("--baseline=off", x64_args)

    def test_icu_rejects_non_linux_targets(self):
        with self.assertRaisesRegex(bunbuild.BunBuildError, "not yet qualified"):
            bunbuild.prepare_icu(Path("/root"), "aarch64-apple-darwin", {}, Path("/webkit"), Path("/llvm/bin"), None)

    def test_darwin_builds_against_the_pinned_deployment_target(self):
        prepared: dict[str, object] = {
            "cache_dir": Path("/cache"),
            "language": {"source": Path("/root/source"), "rust": Path("/rust"), "bootstrap_bun": Path("/bun/bun"), "cargo_home": Path("/cargo"), "bun_install_cache": Path("/bic")},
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
        self.assertEqual(env["BUN_BUILD_SEPARATE_DSYM"], "off")
        self.assertEqual(env["MACOSX_DEPLOYMENT_TARGET"], "13.0")


if __name__ == "__main__":
    unittest.main()
